public import Foundation
public import FoundationModels
public import UniformTypeIdentifiers

/// Remote `LanguageModel` targeting the OpenAI Responses wire protocol (`POST .../responses`).
public struct OpenAIResponsesModel: LanguageModel, Sendable {
  /// Stateless `LanguageModelExecutor` for `OpenAIResponsesModel`.
  public struct Executor: LanguageModelExecutor, Sendable {
    /// Opaque, keyless `Sendable & Hashable` executor configuration obtained from
    /// ``OpenAIResponsesModel/executorConfiguration``.
    public struct Configuration: Sendable, Hashable {
      let executorURL: URL
      let id: String
      let support: ModelSupport
      let options: Options
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = OpenAIResponsesModel

    let configuration: Configuration

    /// Creates and validates an executor from a model's opaque configuration.
    ///
    /// - Throws: ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` if
    ///   ``OpenAIResponsesModel/id`` is empty or whitespace-only.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(modelID: configuration.id)
      self.configuration = configuration
    }

    /// Streams a generation request to the Responses endpoint and emits results into `channel`.
    ///
    /// Explicit top-K sampling and random seeds are rejected before authentication.
    public nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: OpenAIResponsesModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      if case .randomProbabilityThreshold(_, .some) = request.generationOptions.samplingMode?.kind {
        try Task.checkCancellation()
        throw RemoteModelError.incompatibleEndpoint(message: "OpenAI Responses doesn't support a sampling seed.")
      }
      try await model.turnDriver(using: configuration).execute(request: request, streamingInto: channel)
    }
  }

  /// Model identifier at the remote endpoint.
  public let id: String
  /// Remote endpoint used for inference.
  public let endpoint: OpenAIEndpoint
  /// Features and input types the model supports before applying the attachment policy.
  public let support: ModelSupport
  /// Responses protocol options.
  public let options: Options
  /// Capabilities declared to `FoundationModels` after applying ``AttachmentPolicy`` to ``ModelSupport``.
  public let capabilities: LanguageModelCapabilities
  private let tokenUsageObserver: TokenUsageObserver?

  /// Pure-value executor configuration required by `LanguageModel`.
  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(
      executorURL: endpoint.api.responses.executorURL, id: id,
      support: support, options: options,
    )
  }

  /// The supplied API prefix with `responses` appended.
  public var endpointURL: URL {
    endpoint.api.responses.url
  }

  /// Creates a remote OpenAI Responses `LanguageModel`.
  public init(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .default,
    options: Options = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.id = id
    self.endpoint = endpoint
    self.support = support
    self.options = options
    self.capabilities = support.declaredCapabilities(for: options.attachments)
    self.tokenUsageObserver = tokenUsageObserver
  }

  /// Reports whether the model accepts a data attachment with the given input type.
  ///
  /// ``ModelSupport/dataAttachmentTypes`` can restrict inputs to exact types.
  /// Images require `.vision` in ``capabilities``. Text, PDF, and document inputs depend on their
  /// respective ``AttachmentPolicy`` budgets and the file formats supported by Responses.
  @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
    BridgedGenerationRequest.supportsDataAttachmentType(
      type,
      support: support,
      attachments: options.attachments,
      documentFormats: Dialect.documentFormats,
    )
  }

  // MARK: - Protocol Dialect & Turn Driver

  func turnDriver(using configuration: Executor.Configuration) -> OpenAITurnDriver<Dialect> {
    let options = configuration.options
    return OpenAITurnDriver(
      configuration: OpenAITurnDriverConfiguration(
        executorURL: configuration.executorURL,
        runtimeURL: endpointURL,
        modelID: configuration.id,
        endpoint: endpoint,
        support: configuration.support,
        execution: options.execution,
        attachments: options.attachments,
        reasoningScope: options.reasoningScope,
        structuredOutput: options.structuredOutput,
        toolSchema: options.tools.schema,
        tokenUsageObserver: tokenUsageObserver,
      ),
      dialect: Dialect(configuration: configuration),
    )
  }

  struct Dialect: OpenAIProtocolDialect {
    static let documentFormats = InlineDocument.Format.responses
    let configuration: Executor.Configuration

    var protocolID: String { "responses" }
    var roundPrefixTag: String { "r" }

    func buildRequestBody(context: OpenAIRequestBuildContext) throws -> JSONObject {
      try OpenAIResponsesModel.buildRequestBody(context: context, configuration: configuration)
    }

    func makeTurnDecoder(output: PreparedGenerationSchema?) -> TurnDecoder {
      TurnDecoder(output: output)
    }
  }

  struct TurnDecoder: OpenAITurnDecoder {
    private var accumulator: OpenAIResponsesSSEAccumulator
    private let structuredEntryKey: String?

    var isTerminal: Bool {
      accumulator.seenCompleted || accumulator.incompleteReason != nil || accumulator.seenDoneSentinel
    }

    init(output: PreparedGenerationSchema?) {
      accumulator = OpenAIResponsesSSEAccumulator(
        suppressesCommentaryForStructuredOutput: output != nil, usesEnvelope: output?.usesEnvelope == true,
      )
      structuredEntryKey = output == nil ? nil : "resp_structured"
    }

    mutating func ingestSSEEvent(_ event: SSEEvent, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.process(event: event)
      if let errorPayload = accumulator.wireErrorPayload {
        throw attempt.decodeEmbeddedError(from: errorPayload)
      }
      return mapEmissions(emissions)
    }

    mutating func finishSSE() -> [OpenAITurnDelta] {
      []
    }

    mutating func ingestUnaryJSON(_ root: JSONObject, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.ingestNonStreamingJSON(root)
      if let errorPayload = accumulator.wireErrorPayload {
        throw attempt.decodeEmbeddedError(from: errorPayload)
      }
      return mapEmissions(emissions)
    }

    func finalize(isStreaming: Bool, origin: String, didEmitResponseText: Bool) -> OpenAINormalizedTurn {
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
          OpenAIReplayMetadata.outputOrder: accumulator.replayOrder(for: item.outputIndex),
        ]
        if let enc = item.encryptedContent, !enc.isEmpty {
          meta[OpenAIReplayMetadata.encryptedContent] = enc
        }
        meta[OpenAIReplayMetadata.itemJSON] = item.replayJSON
        return OpenAINormalizedReasoningItem(
          entryKey: "reasoning_\(item.outputIndex)",
          visibleText: item.visibleText,
          signature: item.encryptedContent.flatMap { $0.isEmpty ? nil : Data($0.utf8) },
          metadata: meta,
        )
      }

      var toolCalls = accumulator.extractFunctionCalls().map { call in
        let arguments = call.arguments.trimmed
        var meta: [String: any ConvertibleToGeneratedContent & Sendable] = [
          OpenAIReplayMetadata.origin: origin,
          OpenAIReplayMetadata.wireKind: "responses_function_call",
          OpenAIReplayMetadata.rawArguments: arguments,
          OpenAIReplayMetadata.outputOrder: accumulator.replayOrder(for: call.outputIndex),
        ]
        meta[OpenAIReplayMetadata.itemJSON] = call.replayJSON
        return OpenAINormalizedToolCall(
          callID: call.callID,
          name: call.name,
          arguments: arguments,
          metadata: meta,
          corruptionDetail: call.arguments.corruptionDetail,
        )
      }

      var displaysResponse = toolCalls.isEmpty || didEmitResponseText
      let records = accumulator.extractMessages()
      var messages = buildMessages(from: records, origin: origin)
      let displayedKeys: Set<String>
      if let structuredEntryKey, var last = messages.last {
        if messages.count > 1 { last.text = messages.map(\.text).joined() }
        // The driver also backfills envelopes completed only by the ordered terminal snapshot.
        if accumulator.usesEnvelope && !last.text.allSatisfy(\.isWhitespace) { displaysResponse = true }
        displayedKeys = displaysResponse ? [last.entryKey] : []
        last.entryKey = structuredEntryKey
        messages = [last]
      } else {
        displayedKeys = Set(messages.map(\.entryKey))
      }
      let heldMessages = records.compactMap { record -> JSONValue? in
        guard !displayedKeys.contains(record.entryKey) else { return nil }
        return ["at": .integer(Int64(record.order)), "item": .object(record.snapshot)]
      }
      if !heldMessages.isEmpty {
        let encoded = JSONValue.array(heldMessages).encodedString()
        if displaysResponse, let last = messages.indices.last {
          messages[last].metadata[OpenAIReplayMetadata.heldMessagesJSON] = encoded
        } else if let first = toolCalls.indices.first {
          toolCalls[first].metadata[OpenAIReplayMetadata.heldMessagesJSON] = encoded
        }
      }
      let refusals = accumulator.extractRefusals()
      return OpenAINormalizedTurn(
        prematureEOFMessage: prematureEOFMessage,
        usage: accumulator.usage,
        reasoningItems: reasoningItems,
        toolCalls: toolCalls,
        messages: messages,
        refusalText: refusals.isEmpty ? nil : refusals.joined(separator: " "),
        isContentFiltered: accumulator.incompleteReason == "content_filter",
        incompleteReason: accumulator.incompleteReason,
      )
    }

    private func mapEmissions(_ emissions: [OpenAIResponsesSSEAccumulator.Emission]) -> [OpenAITurnDelta] {
      emissions.map { emission in
        switch emission {
        case .reasoningDelta(let outputIndex, let text):
          .reasoning(entryKey: "reasoning_\(outputIndex)", text: text)
        case .textDelta(let entryID, let text):
          .text(entryKey: structuredEntryKey ?? entryID, text: text)
        }
      }
    }

    private func buildMessages(
      from records: [OpenAIResponsesSSEAccumulator.DecodedMessageItem],
      origin: String,
    ) -> [OpenAINormalizedMessage] {
      let base: [String: any ConvertibleToGeneratedContent & Sendable] = [
        OpenAIReplayMetadata.origin: origin,
        OpenAIReplayMetadata.wireKind: "responses_message",
      ]
      let messages = records.compactMap { item -> OpenAINormalizedMessage? in
        guard let text = item.visibleText else { return nil }
        var meta = base
        meta[OpenAIReplayMetadata.outputOrder] = item.order
        if let phase = item.phase, !phase.isEmpty {
          meta[OpenAIReplayMetadata.phase] = phase
        }
        meta[OpenAIReplayMetadata.itemJSON] = item.snapshot.encodedString()
        return OpenAINormalizedMessage(entryKey: item.entryKey, text: text, metadata: meta)
      }
      // Replace only the logical answer, keeping the original message records for replay.
      if !accumulator.fallbackOutputText.isEmpty,
        messages.isEmpty || (accumulator.usesEnvelope && messages.allSatisfy({ $0.text.allSatisfy(\.isWhitespace) }))
      {
        return [.init(entryKey: "resp_fallback", text: accumulator.fallbackOutputText, metadata: base)]
      }
      return messages
    }
  }
}
