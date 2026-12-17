public import Foundation
public import FoundationModels
public import UniformTypeIdentifiers

/// Remote `LanguageModel` targeting the OpenAI Chat Completions wire protocol (`POST .../chat/completions`).
public struct OpenAIChatCompletionsModel: LanguageModel, Sendable {
  /// Stateless `LanguageModelExecutor` for `OpenAIChatCompletionsModel`.
  public struct Executor: LanguageModelExecutor, Sendable {
    /// Pure-value `Hashable & Sendable` executor configuration (strictly keyless and closure-free).
    public struct Configuration: Hashable, Sendable {
      /// Base URL of the OpenAI-compatible Chat Completions endpoint.
      public var baseURL: URL
      /// Target model identifier sent in the request payload.
      public var modelID: String
      /// Pure-value Chat Completions protocol options.
      public var options: OpenAIChatCompletionsOptions

      /// Creates a keyless executor configuration for Chat Completions.
      public init(
        baseURL: URL,
        modelID: String,
        options: OpenAIChatCompletionsOptions = .default,
      ) {
        self.baseURL = baseURL
        self.modelID = modelID
        self.options = options
      }
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = OpenAIChatCompletionsModel

    /// Pure-value configuration used by this executor instance.
    public let configuration: Configuration

    /// Creates and validates an executor from a pure-value configuration.
    ///
    /// - Throws: ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` if
    ///   ``Configuration/baseURL`` is not an `http`/`https` URL with a non-empty host or if
    ///   ``Configuration/modelID`` is empty or whitespace-only.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(baseURL: configuration.baseURL, modelID: configuration.modelID)
      self.configuration = configuration
    }

    /// Streams a generation request to the Chat Completions endpoint and emits results into `channel`.
    public nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: OpenAIChatCompletionsModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      try await model.turnDriver.execute(request: request, streamingInto: channel)
    }
  }

  /// Pure-value executor configuration for this model instance.
  public let configuration: Executor.Configuration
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

  /// Pure-value executor configuration required by `LanguageModel`.
  public var executorConfiguration: Executor.Configuration { configuration }

  /// Resolved `POST .../chat/completions` endpoint URL for this model.
  ///
  /// Returns ``Executor/Configuration/baseURL`` unchanged if the base URL is invalid; invalid base
  /// URLs throw ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` when
  /// initializing ``Executor`` or executing a turn.
  public var endpointURL: URL {
    EndpointURLResolver.resolve(baseURL: configuration.baseURL, target: .openAIChatCompletions)
  }

  /// Creates a remote OpenAI Chat Completions `LanguageModel`.
  public init(
    baseURL: URL,
    modelID: String,
    authentication: RemoteAuthentication,
    options: OpenAIChatCompletionsOptions = .default,
    capabilities: LanguageModelCapabilities = LanguageModelCapabilities([
      .vision, .guidedGeneration, .reasoning, .toolCalling,
    ]),
    transport: any HTTPTransport = URLSessionHTTPTransport.shared,
    outboundRequestObserver: OutboundRequestObserver? = nil,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.configuration = Executor.Configuration(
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
    /// ``OpenAIChatCompletionsOptions/pdfAttachments`` has a positive
    /// ``PDFAttachmentOptions/maxTotalBytes``.
    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
      BridgedGenerationRequest.supportsDataAttachmentType(
        type,
        capabilities: capabilities,
        pdfAttachments: configuration.options.pdfAttachments,
      )
    }
  #endif

  // MARK: - Protocol Dialect & Turn Driver

  var turnDriver: OpenAITurnDriver<Dialect> {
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
      dialect: Dialect(model: self),
    )
  }

  struct Dialect: OpenAIProtocolDialect {
    let model: OpenAIChatCompletionsModel

    var endpointTarget: InferenceEndpointTarget { .openAIChatCompletions }
    var roundPrefixTag: String { "c" }

    func buildRequest(context: OpenAIRequestBuildContext) throws -> HTTPRequest {
      try model.buildRequest(context: context)
    }

    func makeTurnDecoder(request: LanguageModelExecutorGenerationRequest) -> TurnDecoder {
      TurnDecoder(extractsTaggedReasoning: model.configuration.options.extractsTaggedReasoning)
    }
  }

  struct TurnDecoder: OpenAITurnDecoder {
    private var accumulator: OpenAIChatSSEAccumulator

    init(extractsTaggedReasoning: Bool) {
      self.accumulator = OpenAIChatSSEAccumulator(extractsTaggedReasoning: extractsTaggedReasoning)
    }

    mutating func ingestSSEEvent(_ event: SSEEvent, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.process(event: event)
      if let errorPayload = accumulator.wireErrorPayload {
        throw attempt.decodeEmbeddedError(from: errorPayload)
      }
      return Self.mapEmissions(emissions)
    }

    mutating func finishSSE() -> [OpenAITurnDelta] {
      Self.mapEmissions(accumulator.finish())
    }

    mutating func ingestUnaryJSON(_ root: JSONObject, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.ingestNonStreamingJSON(root)
      if let errorPayload = accumulator.wireErrorPayload {
        throw attempt.decodeEmbeddedError(from: errorPayload)
      }
      return Self.mapEmissions(emissions)
    }

    func finalize(isStreaming: Bool, origin: String) -> OpenAINormalizedTurn {
      let prematureEOFMessage: String? =
        (isStreaming && !accumulator.seenDoneSentinel && accumulator.finishReason == nil)
        ? "Chat Completions stream ended unexpectedly without [DONE] or finish_reason."
        : nil

      let reasoningMeta = Self.buildReasoningMetadata(from: accumulator, origin: origin)
      let signature = accumulator.messageGoogleThoughtSignature.flatMap { $0.isEmpty ? nil : Data($0.utf8) }
      let reasoningItems: [OpenAINormalizedReasoningItem] =
        (signature != nil || !reasoningMeta.isEmpty)
        ? [
          OpenAINormalizedReasoningItem(
            entryKey: "reasoning",
            visibleText: "",
            signature: signature,
            metadata: reasoningMeta,
          )
        ]
        : []

      let toolCalls = accumulator.toolCallAssembler.finalize().map { call in
        var callMeta: [String: any ConvertibleToGeneratedContent & Sendable] = [
          OpenAIReplayMetadata.origin: origin,
          OpenAIReplayMetadata.wireKind: "chat_tool_call",
          OpenAIReplayMetadata.rawArguments: call.arguments,
        ]
        if let sig = call.googleThoughtSignature, !sig.isEmpty {
          callMeta[OpenAIReplayMetadata.googleThoughtSignature] = sig
        }
        return OpenAINormalizedToolCall(
          callID: call.id,
          name: call.name,
          arguments: call.arguments,
          metadata: callMeta,
          corruptionDetail: nil,
        )
      }

      return OpenAINormalizedTurn(
        prematureEOFMessage: prematureEOFMessage,
        usage: accumulator.usage ?? .zero,
        reasoningItems: reasoningItems,
        toolCalls: toolCalls,
        responseText: accumulator.answerText,
        defaultResponseEntryKey: "response",
        responseMetadata: [:],
        refusalText: accumulator.refusalText.isEmpty ? nil : accumulator.refusalText,
        isContentFiltered: accumulator.finishReason == "content_filter",
        incompleteReason: nil,
      )
    }

    private static func mapEmissions(_ emissions: [OpenAIChatSSEAccumulator.Emission]) -> [OpenAITurnDelta] {
      emissions.map { emission in
        switch emission {
        case .reasoningDelta(let text):
          .reasoning(entryKey: "reasoning", text: text)
        case .textDelta(let text):
          .text(entryKey: "response", text: text)
        }
      }
    }

    private static func buildReasoningMetadata(
      from acc: OpenAIChatSSEAccumulator,
      origin: String,
    ) -> [String: any ConvertibleToGeneratedContent & Sendable] {
      var meta: [String: any ConvertibleToGeneratedContent & Sendable] = [:]
      if !acc.reasoningContentText.isEmpty {
        meta[OpenAIReplayMetadata.reasoningContent] = acc.reasoningContentText
        meta[OpenAIReplayMetadata.reasoningDialect] = OpenAIChatReasoningDialect.reasoningContent.rawValue
      }
      if !acc.genericReasoningText.isEmpty {
        meta[OpenAIReplayMetadata.reasoningText] = acc.genericReasoningText
        if meta[OpenAIReplayMetadata.reasoningDialect] == nil {
          meta[OpenAIReplayMetadata.reasoningDialect] = OpenAIChatReasoningDialect.reasoning.rawValue
        }
      }
      if !acc.reasoningDetailsMerger.isEmpty {
        let arrayJSON = JSONValue.array(acc.reasoningDetailsMerger.mergedArray()).encodedString()
        meta[OpenAIReplayMetadata.reasoningDetailsJSON] = arrayJSON
        if meta[OpenAIReplayMetadata.reasoningDialect] == nil {
          meta[OpenAIReplayMetadata.reasoningDialect] = OpenAIChatReasoningDialect.reasoning.rawValue
        }
      }
      if !acc.taggedVerbatimBlock.isEmpty {
        meta[OpenAIReplayMetadata.taggedReasoningVerbatim] = acc.taggedVerbatimBlock
      }
      if let sig = acc.messageGoogleThoughtSignature, !sig.isEmpty {
        meta[OpenAIReplayMetadata.googleThoughtSignature] = sig
        if meta[OpenAIReplayMetadata.reasoningDialect] == nil {
          meta[OpenAIReplayMetadata.reasoningDialect] = OpenAIChatReasoningDialect.googleThoughtSignature.rawValue
        }
      }
      if !meta.isEmpty {
        meta[OpenAIReplayMetadata.origin] = origin
        meta[OpenAIReplayMetadata.wireKind] = "chat_reasoning"
      }
      return meta
    }
  }
}
