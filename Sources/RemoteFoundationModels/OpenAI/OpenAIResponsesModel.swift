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
      let hostedTools: [HostedTool]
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
  /// Features and file inputs, defaulting to ``ModelSupport/openAIResponses``.
  public let support: ModelSupport
  /// Server-executed hosted tools authorized for this model.
  public let hostedTools: [HostedTool]
  /// Responses protocol options.
  public let options: Options
  /// Capabilities declared to `FoundationModels` by ``ModelSupport``.
  public let capabilities: LanguageModelCapabilities
  private let tokenUsageObserver: TokenUsageObserver?

  /// Pure-value executor configuration required by `LanguageModel`.
  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(
      executorURL: endpoint.api.responses.executorURL, id: id,
      support: support, hostedTools: hostedTools, options: options,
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
    support: ModelSupport = .openAIResponses,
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

  /// Reports whether this type can be encoded in a Responses prompt or tool result.
  ///
  /// Images require `.vision`. Declare UTF-8 text files, documents, and audio in ``ModelSupport/fileInputs``.
  /// This doesn't check server support.
  @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
    BridgedGenerationRequest.supportsDataAttachmentType(
      type, support: support, audioPolicy: .openAIResponses,
    )
  }

  /// Reports whether this model accepts emitting a `Transcript.DataEntry` of `type`.
  @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataEntryType(_ type: UTType) async throws -> Bool {
    support.supportsDataEntryType(type)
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
        imageEncoding: options.imageEncoding,
        reasoningScope: options.reasoningScope,
        structuredOutput: options.structuredOutput,
        toolSchema: options.tools.schema,
        tokenUsageObserver: tokenUsageObserver,
      ),
      dialect: Dialect(configuration: configuration),
    )
  }

  struct Dialect: OpenAIProtocolDialect {
    static let supportsToolMedia = true
    static let audioInputPolicy = BridgedGenerationRequest.AudioInputPolicy.openAIResponses
    let configuration: Executor.Configuration

    var protocolID: String { "responses" }
    var roundPrefixTag: String { "r" }

    func buildRequest(context: OpenAIRequestBuildContext) throws -> OpenAIBuiltRequest {
      try OpenAIResponsesModel.buildRequest(context: context, configuration: configuration)
    }

    func makeTurnDecoder(output: PreparedGenerationSchema?) -> TurnDecoder {
      let configuredFormat =
        configuration.hostedTools.compactMap { tool -> ModelSupport.ImageOutputFormat? in
          if case .imageGeneration(let config) = tool { return config.outputFormat }
          return nil
        }.first ?? .png
      return TurnDecoder(
        output: output,
        defaultImageFormat: configuredFormat,
        suppressesCitationOffsets: output != nil,
      )
    }
  }

  struct TurnDecoder: OpenAITurnDecoder {
    private var accumulator: OpenAIResponsesSSEAccumulator
    private let structuredEntryKey: String?
    private let defaultImageFormat: ModelSupport.ImageOutputFormat
    private let suppressesCitationOffsets: Bool

    var isTerminal: Bool {
      accumulator.seenCompleted || accumulator.incompleteReason != nil || accumulator.seenDoneSentinel
    }

    init(
      output: PreparedGenerationSchema?,
      defaultImageFormat: ModelSupport.ImageOutputFormat = .png,
      suppressesCitationOffsets: Bool = false,
    ) {
      accumulator = OpenAIResponsesSSEAccumulator(
        suppressesCommentaryForStructuredOutput: output != nil,
        usesEnvelope: output?.usesEnvelope == true,
        defaultImageFormat: defaultImageFormat,
      )
      structuredEntryKey = output == nil ? nil : "resp_structured"
      self.defaultImageFormat = defaultImageFormat
      self.suppressesCitationOffsets = suppressesCitationOffsets || output?.usesEnvelope == true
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

    func finalize(
      isStreaming: Bool,
      origin: String,
      roundPrefix: String,
      didEmitResponseText: Bool,
    ) -> OpenAINormalizedTurn {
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

      var dataEntries: [OpenAINormalizedDataEntry] = []
      for hosted in accumulator.extractHostedToolItems() {
        if hosted.type == "image_generation_call" {
          if let imageEntry = OpenAIResponsesDataEntryBuilder.makeCompletedImage(
            outputIndex: hosted.outputIndex,
            item: hosted.item,
            fallbackFormat: defaultImageFormat,
          ) {
            dataEntries.append(.init(entryKey: "img_\(hosted.outputIndex)", entry: imageEntry, isFinalMedia: true))
          }
        } else if let toolEntry = OpenAIResponsesDataEntryBuilder.makeHostedToolOutput(
          outputIndex: hosted.outputIndex,
          item: hosted.item,
        ) {
          dataEntries.append(.init(entryKey: "hosted_\(hosted.outputIndex)", entry: toolEntry))
        }
      }

      if let structuredEntryKey {
        let combinedAnnotations = records.flatMap(\.annotations)
        let responseText = messages.last?.text ?? ""
        if let citations = OpenAIResponsesDataEntryBuilder.makeCitations(
          from: combinedAnnotations,
          responseText: responseText,
          responseEntryID: "\(roundPrefix)_\(structuredEntryKey)",
          suppressesOffsets: suppressesCitationOffsets,
        ) {
          dataEntries.append(.init(entryKey: "citations_\(structuredEntryKey)", entry: citations))
        }
      } else {
        for record in records where !record.annotations.isEmpty {
          if let text = record.visibleText,
            let citations = OpenAIResponsesDataEntryBuilder.makeCitations(
              from: record.annotations,
              responseText: text,
              responseEntryID: "\(roundPrefix)_\(record.entryKey)",
            )
          {
            dataEntries.append(.init(entryKey: "citations_\(record.entryKey)", entry: citations))
          }
        }
      }

      let refusals = accumulator.extractRefusals()
      return OpenAINormalizedTurn(
        prematureEOFMessage: prematureEOFMessage,
        usage: accumulator.usage,
        reasoningItems: reasoningItems,
        toolCalls: toolCalls,
        messages: messages,
        dataEntries: dataEntries,
        hasUnfinishedMedia: accumulator.hasUnfinishedImageGeneration,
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
        case .partialImage(let entryKey, let entry):
          .dataEntry(entryKey: entryKey, entry: entry)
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
