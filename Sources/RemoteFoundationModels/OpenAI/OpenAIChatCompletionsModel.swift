public import Foundation
public import FoundationModels
public import UniformTypeIdentifiers

/// Remote `LanguageModel` targeting the OpenAI Chat Completions wire protocol (`POST .../chat/completions`).
public struct OpenAIChatCompletionsModel: LanguageModel, Sendable {
  /// Default capability set advertised by `OpenAIChatCompletionsModel`.
  public static let defaultCapabilities = LanguageModelCapabilities([
    .vision,
    .guidedGeneration,
    .reasoning,
    .toolCalling,
  ])

  /// Stateless `LanguageModelExecutor` for `OpenAIChatCompletionsModel`.
  public struct Executor: LanguageModelExecutor, Sendable {
    /// Opaque, keyless `Sendable & Hashable` executor configuration obtained from
    /// ``OpenAIChatCompletionsModel/executorConfiguration``.
    public struct Configuration: Sendable, Hashable {
      let baseURL: URL?
      let id: String
      let options: Options
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = OpenAIChatCompletionsModel

    let configuration: Configuration

    /// Creates and validates an executor from a model's opaque configuration.
    ///
    /// - Throws: ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` if
    ///   the endpoint's ``RemoteEndpoint/baseURL`` is not an `http`/`https` URL with a non-empty
    ///   host or if ``OpenAIChatCompletionsModel/id`` is empty or whitespace-only.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(baseURL: configuration.baseURL, modelID: configuration.id)
      self.configuration = configuration
    }

    /// Streams a generation request to the Chat Completions endpoint and emits results into `channel`.
    public nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: OpenAIChatCompletionsModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      try await model.turnDriver(using: configuration).execute(request: request, streamingInto: channel)
    }
  }

  /// Model identifier at the remote endpoint.
  public let id: String
  /// Remote endpoint used for inference.
  public let endpoint: RemoteEndpoint
  /// Chat Completions protocol options.
  public let options: Options
  /// Capabilities exposed to `FoundationModels` for this model instance.
  public let capabilities: LanguageModelCapabilities
  private let tokenUsageObserver: TokenUsageObserver?

  /// Pure-value executor configuration required by `LanguageModel`.
  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(baseURL: endpoint.executorBaseURL, id: id, options: options)
  }

  /// Resolved `POST .../chat/completions` endpoint URL for this model.
  ///
  /// Returns ``RemoteEndpoint/baseURL`` unchanged if the base URL is invalid; invalid base URLs throw
  /// ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` when initializing
  /// ``Executor`` or executing a turn.
  public var endpointURL: URL {
    EndpointURLResolver.resolve(baseURL: endpoint.baseURL, target: .openAIChatCompletions)
  }

  /// Creates a remote OpenAI Chat Completions `LanguageModel`.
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

  // MARK: - Protocol Dialect & Turn Driver

  func turnDriver(using configuration: Executor.Configuration) -> OpenAITurnDriver<Dialect> {
    let options = configuration.options
    return OpenAITurnDriver(
      configuration: OpenAITurnDriverConfiguration(
        baseURL: configuration.baseURL,
        modelID: configuration.id,
        endpoint: endpoint,
        capabilities: capabilities,
        imageEncoding: options.imageEncoding,
        pdfAttachments: options.pdfAttachments,
        replaysPriorTurnReasoning: options.replaysPriorTurnReasoning,
        sseIdleTimeout: options.sseIdleTimeout,
        retryPolicy: options.retryPolicy,
        schemaEncoding: options.schemaEncoding,
        tokenUsageObserver: tokenUsageObserver,
      ),
      dialect: Dialect(configuration: configuration),
    )
  }

  struct Dialect: OpenAIProtocolDialect {
    let configuration: Executor.Configuration

    var endpointTarget: InferenceEndpointTarget { .openAIChatCompletions }
    var roundPrefixTag: String { "c" }

    func buildRequest(context: OpenAIRequestBuildContext) throws -> HTTPRequest {
      try OpenAIChatCompletionsModel.buildRequest(context: context, configuration: configuration)
    }

    func makeTurnDecoder(request: LanguageModelExecutorGenerationRequest) -> TurnDecoder {
      TurnDecoder(extractsTaggedReasoning: configuration.options.extractsTaggedReasoning)
    }
  }

  struct TurnDecoder: OpenAITurnDecoder {
    private var accumulator: OpenAIChatSSEAccumulator

    // A gateway can send usage before [DONE] even if the request did not ask for it.
    var isTerminal: Bool {
      accumulator.seenDoneSentinel || accumulator.receivedFinalUsage
    }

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
        let arguments = call.arguments.trimmed
        var callMeta: [String: any ConvertibleToGeneratedContent & Sendable] = [
          OpenAIReplayMetadata.origin: origin,
          OpenAIReplayMetadata.wireKind: "chat_tool_call",
          OpenAIReplayMetadata.rawArguments: arguments,
        ]
        if let sig = call.googleThoughtSignature, !sig.isEmpty {
          callMeta[OpenAIReplayMetadata.googleThoughtSignature] = sig
        }
        return OpenAINormalizedToolCall(
          callID: call.id,
          name: call.name,
          arguments: arguments,
          metadata: callMeta,
          corruptionDetail: call.arguments.corruptionDetail,
        )
      }

      return OpenAINormalizedTurn(
        prematureEOFMessage: prematureEOFMessage,
        usage: accumulator.usage ?? .zero,
        reasoningItems: reasoningItems,
        toolCalls: toolCalls,
        messages: [.init(entryKey: "response", text: accumulator.answerText)],
        refusalText: accumulator.refusalText.isEmpty ? nil : accumulator.refusalText,
        isContentFiltered: accumulator.finishReason == "content_filter",
        incompleteReason: accumulator.finishReason.flatMap { $0 == "length" || $0 == "incomplete" ? $0 : nil },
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
        meta[OpenAIReplayMetadata.reasoningDialect] = ReasoningDialect.reasoningContent.rawValue
      }
      if !acc.genericReasoningText.isEmpty {
        meta[OpenAIReplayMetadata.reasoningText] = acc.genericReasoningText
        if meta[OpenAIReplayMetadata.reasoningDialect] == nil {
          meta[OpenAIReplayMetadata.reasoningDialect] = ReasoningDialect.reasoning.rawValue
        }
      }
      if !acc.reasoningDetailsMerger.isEmpty {
        let arrayJSON = JSONValue.array(acc.reasoningDetailsMerger.mergedArray()).encodedString()
        meta[OpenAIReplayMetadata.reasoningDetailsJSON] = arrayJSON
        if meta[OpenAIReplayMetadata.reasoningDialect] == nil {
          meta[OpenAIReplayMetadata.reasoningDialect] = ReasoningDialect.reasoning.rawValue
        }
      }
      if !acc.taggedVerbatimBlock.isEmpty {
        meta[OpenAIReplayMetadata.taggedReasoningVerbatim] = acc.taggedVerbatimBlock
      }
      if let sig = acc.messageGoogleThoughtSignature, !sig.isEmpty {
        meta[OpenAIReplayMetadata.googleThoughtSignature] = sig
        if meta[OpenAIReplayMetadata.reasoningDialect] == nil {
          meta[OpenAIReplayMetadata.reasoningDialect] = ReasoningDialect.googleThoughtSignature.rawValue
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
