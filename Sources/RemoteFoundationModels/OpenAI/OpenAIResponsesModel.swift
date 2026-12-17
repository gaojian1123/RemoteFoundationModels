public import Foundation
public import FoundationModels
#if canImport(FoundationModels, _version: 2.1.14)
  public import UniformTypeIdentifiers
#endif

/// Remote `LanguageModel` targeting the OpenAI Responses wire protocol (`POST .../responses`).
public struct OpenAIResponsesModel: LanguageModel, Sendable {
  /// Default OpenAI API base URL (`https://api.openai.com/v1`).
  public static let defaultBaseURL: URL = {
    guard let url = URL(string: "https://api.openai.com/v1") else {
      preconditionFailure("Invalid default OpenAI base URL literal.")
    }
    return url
  }()

  /// Default capability set advertised by `OpenAIResponsesModel`.
  public static let defaultCapabilities = LanguageModelCapabilities([
    .vision,
    .guidedGeneration,
    .reasoning,
    .toolCalling,
  ])

  /// Stateless `LanguageModelExecutor` for `OpenAIResponsesModel`.
  public struct Executor: LanguageModelExecutor, Sendable {
    /// Opaque, keyless `Sendable & Hashable` executor configuration obtained from
    /// ``OpenAIResponsesModel/executorConfiguration``.
    public struct Configuration: Sendable, Hashable {
      let baseURL: URL
      let modelID: String
      let options: OpenAIResponsesOptions
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = OpenAIResponsesModel

    let configuration: Configuration

    /// Creates and validates an executor from a model's opaque configuration.
    ///
    /// - Throws: ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` if
    ///   the originating model's ``OpenAIResponsesModel/baseURL`` is not an `http`/`https` URL
    ///   with a non-empty host or if ``OpenAIResponsesModel/modelID`` is empty or whitespace-only.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(baseURL: configuration.baseURL, modelID: configuration.modelID)
      self.configuration = configuration
    }

    /// Streams a generation request to the Responses endpoint and emits results into `channel`.
    public nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: OpenAIResponsesModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      try await model.turnDriver(using: configuration).execute(request: request, streamingInto: channel)
    }
  }

  /// Pure-value executor configuration required by `LanguageModel`.
  public let executorConfiguration: Executor.Configuration
  /// Capabilities exposed to `FoundationModels` for this model instance.
  public let capabilities: LanguageModelCapabilities
  /// Authentication strategy used to authorize outbound requests.
  public let authentication: RemoteAuthentication
  /// HTTP transport used to execute streaming and unary requests.
  public let transport: any HTTPTransport
  /// Optional sanitized observer invoked immediately before dispatching each request.
  public let outboundRequestObserver: OutboundRequestObserver?
  /// Optional observer invoked whenever an inference attempt reports token usage.
  public let tokenUsageObserver: TokenUsageObserver?

  /// Base URL configured for this model instance.
  public var baseURL: URL { executorConfiguration.baseURL }
  /// Target model identifier configured for this model instance.
  public var modelID: String { executorConfiguration.modelID }
  /// Pure-value Responses API protocol options configured for this model instance.
  public var options: OpenAIResponsesOptions { executorConfiguration.options }

  /// Resolved `POST .../responses` endpoint URL for this model.
  ///
  /// Returns ``baseURL`` unchanged if the base URL is invalid; invalid base URLs throw
  /// ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` when initializing
  /// ``Executor`` or executing a turn.
  public var endpointURL: URL {
    EndpointURLResolver.resolve(baseURL: baseURL, target: .openAIResponses)
  }

  /// Creates a remote OpenAI Responses `LanguageModel`.
  public init(
    baseURL: URL,
    modelID: String,
    authentication: RemoteAuthentication,
    options: OpenAIResponsesOptions = .default,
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
    /// ``OpenAIResponsesOptions/pdfAttachments`` has ``PDFAttachmentOptions/maxTotalBytes``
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

  // MARK: - Protocol Dialect & Turn Driver

  func turnDriver(using configuration: Executor.Configuration) -> OpenAITurnDriver<Dialect> {
    let options = configuration.options
    return OpenAITurnDriver(
      configuration: OpenAITurnDriverConfiguration(
        baseURL: configuration.baseURL,
        modelID: configuration.modelID,
        capabilities: capabilities,
        imageEncoding: options.imageEncoding,
        pdfAttachments: options.pdfAttachments,
        replaysPriorTurnReasoning: options.replaysPriorTurnReasoning,
        sseIdleTimeout: options.sseIdleTimeout,
        retryPolicy: options.retryPolicy,
        schemaEncoding: options.schemaEncoding,
        authentication: authentication,
        transport: transport,
        outboundRequestObserver: outboundRequestObserver,
        tokenUsageObserver: tokenUsageObserver,
      ),
      dialect: Dialect(configuration: configuration),
    )
  }

  struct Dialect: OpenAIProtocolDialect {
    let configuration: Executor.Configuration

    var endpointTarget: InferenceEndpointTarget { .openAIResponses }
    var roundPrefixTag: String { "r" }

    func buildRequest(context: OpenAIRequestBuildContext) throws -> HTTPRequest {
      try OpenAIResponsesModel.buildRequest(context: context, configuration: configuration)
    }

    func makeTurnDecoder(request: LanguageModelExecutorGenerationRequest) -> TurnDecoder {
      TurnDecoder(suppressesCommentaryForStructuredOutput: request.schema != nil)
    }
  }

  struct TurnDecoder: OpenAITurnDecoder {
    private var accumulator: OpenAIResponsesSSEAccumulator

    init(suppressesCommentaryForStructuredOutput: Bool) {
      self.accumulator = OpenAIResponsesSSEAccumulator(
        suppressesCommentaryForStructuredOutput: suppressesCommentaryForStructuredOutput
      )
    }

    mutating func ingestSSEEvent(_ event: SSEEvent, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.process(event: event)
      if let errorPayload = accumulator.wireErrorPayload {
        throw attempt.decodeEmbeddedError(from: errorPayload)
      }
      return Self.mapEmissions(emissions)
    }

    mutating func finishSSE() -> [OpenAITurnDelta] {
      []
    }

    mutating func ingestUnaryJSON(_ root: JSONObject, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.ingestNonStreamingJSON(root)
      if let errorPayload = accumulator.wireErrorPayload {
        throw attempt.decodeEmbeddedError(from: errorPayload)
      }
      return Self.mapEmissions(emissions)
    }

    func finalize(isStreaming: Bool, origin: String) -> OpenAINormalizedTurn {
      let prematureEOFMessage: String?
      if isStreaming && !accumulator.seenCompleted && accumulator.incompleteReason == nil {
        prematureEOFMessage =
          accumulator.seenDoneSentinel
          ? "Responses stream ended after [DONE] without response.completed or response.incomplete."
          : "Responses stream ended unexpectedly before response.completed."
      } else {
        prematureEOFMessage = nil
      }

      let reasoningItems = accumulator.extractReasoningItems().map { item in
        var meta: [String: any ConvertibleToGeneratedContent & Sendable] = [
          OpenAIReplayMetadata.origin: origin,
          OpenAIReplayMetadata.wireKind: "responses_reasoning",
          OpenAIReplayMetadata.outputOrder: item.outputIndex,
        ]
        if let enc = item.encryptedContent, !enc.isEmpty {
          meta[OpenAIReplayMetadata.encryptedContent] = enc
        }
        if let verbatim = item.verbatimJSON, !verbatim.isEmpty {
          meta[OpenAIReplayMetadata.itemJSON] = verbatim
        }
        return OpenAINormalizedReasoningItem(
          entryKey: "reasoning_\(item.outputIndex)",
          visibleText: item.visibleText,
          signature: item.encryptedContent.flatMap { $0.isEmpty ? nil : Data($0.utf8) },
          metadata: meta,
        )
      }

      let toolCalls = accumulator.extractFunctionCalls().map { call in
        var meta: [String: any ConvertibleToGeneratedContent & Sendable] = [
          OpenAIReplayMetadata.origin: origin,
          OpenAIReplayMetadata.wireKind: "responses_function_call",
          OpenAIReplayMetadata.rawArguments: call.arguments,
          OpenAIReplayMetadata.outputOrder: call.outputIndex,
        ]
        if let verbatim = call.verbatimJSON, !verbatim.isEmpty {
          meta[OpenAIReplayMetadata.itemJSON] = verbatim
        }
        return OpenAINormalizedToolCall(
          callID: call.callID,
          name: call.name,
          arguments: call.arguments,
          metadata: meta,
          corruptionDetail: call.hasConflictingDoneArguments ? "conflicting done arguments" : nil,
        )
      }

      let refusals = accumulator.extractRefusals()
      return OpenAINormalizedTurn(
        prematureEOFMessage: prematureEOFMessage,
        usage: accumulator.usage,
        reasoningItems: reasoningItems,
        toolCalls: toolCalls,
        responseText: accumulator.extractPreferredMessageText(),
        defaultResponseEntryKey: "resp_msg_0",
        responseMetadata: Self.buildResponseMetadata(from: accumulator, origin: origin),
        refusalText: refusals.isEmpty ? nil : refusals.joined(separator: " "),
        isContentFiltered: accumulator.incompleteReason == "content_filter",
        incompleteReason: accumulator.incompleteReason,
      )
    }

    private static func mapEmissions(_ emissions: [OpenAIResponsesSSEAccumulator.Emission]) -> [OpenAITurnDelta] {
      emissions.map { emission in
        switch emission {
        case .reasoningDelta(let outputIndex, let text):
          .reasoning(entryKey: "reasoning_\(outputIndex)", text: text)
        case .textDelta(let entryID, let text):
          .text(entryKey: entryID, text: text)
        }
      }
    }

    private static func buildResponseMetadata(
      from acc: OpenAIResponsesSSEAccumulator,
      origin: String,
    ) -> [String: any ConvertibleToGeneratedContent & Sendable] {
      var meta: [String: any ConvertibleToGeneratedContent & Sendable] = [
        OpenAIReplayMetadata.origin: origin,
        OpenAIReplayMetadata.wireKind: "responses_message",
      ]
      if let lastVisible = acc.extractVisibleMessages().last {
        meta[OpenAIReplayMetadata.outputOrder] = lastVisible.outputIndex
        if let phase = lastVisible.phase, !phase.isEmpty {
          meta[OpenAIReplayMetadata.phase] = phase
        }
        if let verbatim = lastVisible.verbatimJSON, !verbatim.isEmpty {
          meta[OpenAIReplayMetadata.itemJSON] = verbatim
        }
      }
      let heldCommentary = acc.extractHeldCommentaryItems()
      if !heldCommentary.isEmpty {
        let commentaryJSONArray: [JSONValue] = heldCommentary.compactMap { item in
          if let verbatim = item.verbatimJSON, let parsed = try? JSONObject.parse(verbatim) {
            return .object(parsed)
          }
          guard !item.text.isEmpty else { return nil }
          var fallback = JSONObject()
          fallback["type"] = .string("message")
          fallback["role"] = .string("assistant")
          if let phase = item.phase {
            fallback["phase"] = .string(phase)
          }
          fallback["content"] = .array([
            .object(["type": .string("output_text"), "text": .string(item.text)])
          ])
          return .object(fallback)
        }
        if !commentaryJSONArray.isEmpty {
          meta[OpenAIReplayMetadata.heldCommentaryJSON] = JSONValue.array(commentaryJSONArray).encodedString()
        }
      }
      return meta
    }
  }
}
