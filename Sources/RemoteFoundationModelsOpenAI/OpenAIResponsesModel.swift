public import Foundation
public import FoundationModels
public import RemoteFoundationModelsCore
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
      let wireExtension: AnyOpenAICompatibleExtension?
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = OpenAIResponsesModel

    let configuration: Configuration

    /// Creates and validates an executor from a model's opaque configuration.
    ///
    /// - Throws: `RemoteModelError.invalidConfiguration(message:)` if ``OpenAIResponsesModel/id``
    ///   is empty or whitespace-only, `options.maxToolCalls` is less than `1`, `hostedTools`
    ///   contains duplicate kinds or invalid tool parameters, or an attached gateway extension
    ///   configuration is invalid.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(modelID: configuration.id)
      if let maxToolCalls = configuration.options.maxToolCalls, maxToolCalls < 1 {
        throw RemoteModelError.invalidConfiguration(
          message: "OpenAIResponsesModel.Options.maxToolCalls must be at least 1."
        )
      }
      var seenHostedKinds: Set<HostedToolKind> = []
      for tool in configuration.hostedTools {
        guard seenHostedKinds.insert(tool.kind).inserted else {
          throw RemoteModelError.invalidConfiguration(
            message: "Duplicate hosted tool kind '\(tool.kind.rawValue)' in OpenAI Responses hostedTools."
          )
        }
        try tool.validate()
      }
      try configuration.wireExtension?.base.validateConfiguration(modelID: configuration.id)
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
        throw RemoteModelError.invalidRequest(message: "OpenAI Responses doesn't support a sampling seed.")
      }
      try await model.turnDriver(using: configuration).execute(request: request, streamingInto: channel)
    }
  }

  /// Model identifier at the remote endpoint.
  public let id: String
  let endpoint: OpenAIEndpoint
  /// Features and file inputs, defaulting to `ModelSupport.openAIResponses`.
  public let support: ModelSupport
  /// Server-executed hosted tools authorized for this model.
  public let hostedTools: [HostedTool]
  /// Responses protocol options.
  public let options: Options
  /// Capabilities declared to `FoundationModels` by `ModelSupport`.
  public let capabilities: LanguageModelCapabilities
  private let tokenUsageObserver: TokenUsageObserver?
  private let wireExtension: AnyOpenAICompatibleExtension?
  private let responseMetadataObserver: OpenAIResponseMetadataObserver?
  private let defaultInferenceHeaders: [String: String]

  /// Pure-value executor configuration required by `LanguageModel`.
  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(
      executorURL: endpoint.openAIRoutes.responses.executorURL, id: id,
      support: support, hostedTools: hostedTools, options: options,
      wireExtension: wireExtension,
    )
  }

  /// The caller-provided, opaque API prefix configured on the originating endpoint.
  public var baseURL: URL {
    endpoint.baseURL
  }

  /// The supplied API prefix with `responses` appended.
  public var endpointURL: URL {
    endpoint.openAIRoutes.responses.url
  }

  package init(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
    wireExtension: AnyOpenAICompatibleExtension?,
    responseMetadataObserver: OpenAIResponseMetadataObserver? = nil,
    defaultInferenceHeaders: [String: String] = [:],
  ) {
    self.id = id
    self.endpoint = endpoint
    self.support = support
    self.hostedTools = hostedTools
    self.options = options
    self.capabilities = support.declaredCapabilities
    self.tokenUsageObserver = tokenUsageObserver
    self.wireExtension = wireExtension
    self.responseMetadataObserver = responseMetadataObserver
    self.defaultInferenceHeaders = defaultInferenceHeaders
  }

  /// Returns the attached `OpenAICompatibleExtension` if it matches `type`, or `nil` on official instances.
  package func compatibleExtension<E: OpenAICompatibleExtension>(as type: E.Type) -> E? {
    wireExtension?.as(type)
  }

  /// Reports whether this type can be encoded in a Responses prompt or tool result.
  ///
  /// Images require `.vision`. Declare UTF-8 text files, documents, and audio in `ModelSupport.fileInputs`.
  /// This doesn't check server support.
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
    BridgedGenerationRequest.supportsDataAttachmentType(
      type, support: support, audioPolicy: .openAIResponses,
    )
  }

  /// Reports whether this model accepts emitting a `Transcript.DataEntry` of `type`.
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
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
        wireExtension: configuration.wireExtension,
        responseMetadataObserver: responseMetadataObserver,
        defaultInferenceHeaders: defaultInferenceHeaders,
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
        streamExtension: configuration.wireExtension?.base.makeStreamExtension(wireProtocol: .responses),
      )
    }
  }

  struct TurnDecoder: OpenAITurnDecoder {
    private var accumulator: OpenAIResponsesSSEAccumulator
    private var streamExtension: (any OpenAIStreamExtension)?
    private let structuredEntryKey: String?
    private let defaultImageFormat: ModelSupport.ImageOutputFormat
    private let suppressesCitationOffsets: Bool

    var isTerminal: Bool {
      accumulator.seenCompleted || accumulator.incompleteReason != nil || accumulator.seenDoneSentinel
    }

    var isCompletedForFlush: Bool {
      accumulator.allowsTerminalFlush
    }

    init(
      output: PreparedGenerationSchema?,
      defaultImageFormat: ModelSupport.ImageOutputFormat = .png,
      suppressesCitationOffsets: Bool = false,
      streamExtension: (any OpenAIStreamExtension)? = nil,
    ) {
      accumulator = OpenAIResponsesSSEAccumulator(
        suppressesCommentaryForStructuredOutput: output != nil,
        usesEnvelope: output?.usesEnvelope == true,
        defaultImageFormat: defaultImageFormat,
      )
      self.streamExtension = streamExtension
      structuredEntryKey = output == nil ? nil : "resp_structured"
      self.defaultImageFormat = defaultImageFormat
      self.suppressesCitationOffsets = suppressesCitationOffsets || output?.usesEnvelope == true
    }

    mutating func ingestSSEEvent(_ event: SSEEvent, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.process(event: event, streamExtension: &streamExtension)
      if accumulator.hasObservedContainerToolActivity { attempt.markCommitted() }
      try throwIfAccumulatedError(attempt: attempt)
      return accumulator.hasUnsupportedImagePreview ? [] : mapEmissions(emissions)
    }

    mutating func finishSSE() -> [OpenAITurnDelta] {
      mapEmissions(accumulator.finish(streamExtension: &streamExtension))
    }

    mutating func ingestUnaryJSON(_ root: JSONObject, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.ingestNonStreamingJSON(root, streamExtension: &streamExtension)
      if accumulator.hasObservedContainerToolActivity { attempt.markCommitted() }
      try throwIfAccumulatedError(attempt: attempt)
      return mapEmissions(emissions)
    }

    private func throwIfAccumulatedError(attempt: RemoteHTTPAttempt) throws {
      if let errorPayload = accumulator.wireErrorPayload {
        throw attempt.decodeEmbeddedError(from: errorPayload)
      }
      if let interrupted = accumulator.interruptedMessage {
        throw RemoteModelError.responseInterrupted(message: interrupted)
      }
    }

    func finalize(
      isStreaming: Bool,
      resolvedEndpoint: ResolvedInferenceEndpoint,
      protocolID: String,
      roundPrefix: String,
      didEmitResponseText: Bool,
      wireExtension: AnyOpenAICompatibleExtension?,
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

      let extResult = streamExtension?.finalize()
      let effectiveOrigin = OpenAIReplayOrigin.effectiveOrigin(
        resolvedEndpoint: resolvedEndpoint,
        protocolID: protocolID,
        servedModelID: extResult?.servedModelID,
        wireExtension: wireExtension,
      )

      var reasoningItems = accumulator.extractReasoningItems().map { item in
        var meta: [String: any ConvertibleToGeneratedContent & Sendable] = [
          OpenAIReplayMetadata.origin: effectiveOrigin,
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

      if let extResult {
        var extReasoningMeta: [String: any ConvertibleToGeneratedContent & Sendable] = [:]
        for (key, value) in extResult.reasoningReplayMetadata where !value.isEmpty {
          extReasoningMeta[key] = value
        }
        let extSignature = extResult.reasoningSignature.flatMap { $0.isEmpty ? nil : $0 }
        let extReasoningText = accumulator.extensionReasoningText
        let hasExtReasoning = !extReasoningMeta.isEmpty || extSignature != nil || !extReasoningText.isEmpty
        if hasExtReasoning {
          if extReasoningText.isEmpty, let lastIndex = reasoningItems.indices.last {
            for (key, value) in extReasoningMeta where reasoningItems[lastIndex].metadata[key] == nil {
              reasoningItems[lastIndex].metadata[key] = value
            }
            if reasoningItems[lastIndex].signature == nil, let extSignature {
              reasoningItems[lastIndex].signature = extSignature
            }
          } else {
            let minOrder = accumulator.orderedIndices.map(accumulator.replayOrder(for:)).min() ?? 0
            extReasoningMeta[OpenAIReplayMetadata.origin] = effectiveOrigin
            extReasoningMeta[OpenAIReplayMetadata.wireKind] = "responses_reasoning"
            extReasoningMeta[OpenAIReplayMetadata.outputOrder] = minOrder - 1
            reasoningItems.append(
              OpenAINormalizedReasoningItem(
                entryKey: "reasoning_ext",
                visibleText: extReasoningText,
                signature: extSignature,
                metadata: extReasoningMeta,
              ))
          }
        }
      }

      var toolCalls = accumulator.extractFunctionCalls().map { call in
        let arguments = call.arguments.trimmed
        var meta: [String: any ConvertibleToGeneratedContent & Sendable] = [:]
        if let extResult {
          let slot = OpenAIToolCallSlot(index: call.outputIndex, order: 0)
          if let extCallMeta = extResult.toolCallReplayMetadata[slot] {
            for (key, value) in extCallMeta where !value.isEmpty {
              meta[key] = value
            }
          }
        }
        meta[OpenAIReplayMetadata.origin] = effectiveOrigin
        meta[OpenAIReplayMetadata.wireKind] = "responses_function_call"
        meta[OpenAIReplayMetadata.rawArguments] = arguments
        meta[OpenAIReplayMetadata.outputOrder] = accumulator.replayOrder(for: call.outputIndex)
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
      var messages = buildMessages(from: records, origin: effectiveOrigin)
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
      let hostedItems = accumulator.extractHostedToolItems()
      var heldMessages: [JSONValue] =
        accumulator.hasRewrittenSnapshotText
        ? []
        : records.compactMap { record -> JSONValue? in
          guard !displayedKeys.contains(record.entryKey) else { return nil }
          return ["at": .integer(Int64(record.order)), "item": .object(record.snapshot)]
        }
      heldMessages.append(
        contentsOf: OpenAIResponsesDataEntryBuilder.pairedShellReplayRecords(
          from: hostedItems,
          replayOrder: accumulator.replayOrder(for:),
        )
      )
      if !heldMessages.isEmpty {
        let encoded = JSONValue.array(heldMessages).encodedString()
        if displaysResponse, let last = messages.indices.last {
          messages[last].metadata[OpenAIReplayMetadata.heldMessagesJSON] = encoded
        } else if let first = toolCalls.indices.first {
          toolCalls[first].metadata[OpenAIReplayMetadata.heldMessagesJSON] = encoded
        }
      }

      var dataEntries = OpenAIResponsesDataEntryBuilder.makeHostedToolEntries(
        from: hostedItems,
        defaultImageFormat: defaultImageFormat,
      )

      if let citationTargetKey = structuredEntryKey ?? (accumulator.hasRewrittenSnapshotText ? "resp_ext" : nil) {
        let combinedAnnotations = records.flatMap(\.annotations)
        let responseText = messages.last?.text ?? ""
        let suppresses =
          suppressesCitationOffsets || accumulator.hasRewrittenSnapshotText
          || records.contains(where: \.hasRewrittenText)
        if let citations = OpenAIResponsesDataEntryBuilder.makeCitations(
          from: combinedAnnotations,
          responseText: responseText,
          responseEntryID: "\(roundPrefix)_\(citationTargetKey)",
          suppressesOffsets: suppresses,
        ) {
          dataEntries.append(.init(entryKey: "citations_\(citationTargetKey)", entry: citations))
        }
      } else {
        for record in records where !record.annotations.isEmpty {
          if let text = record.visibleText,
            let citations = OpenAIResponsesDataEntryBuilder.makeCitations(
              from: record.annotations,
              responseText: text,
              responseEntryID: "\(roundPrefix)_\(record.entryKey)",
              suppressesOffsets: record.hasRewrittenText,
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
        mediaCorruptionDetail: accumulator.hasUnsupportedImagePreview
          ? "Unsupported Responses image preview format." : nil,
        hasUnfinishedMedia: accumulator.hasUnfinishedImageGeneration,
        refusalText: refusals.isEmpty ? nil : refusals.joined(separator: " "),
        isContentFiltered: accumulator.incompleteReason == "content_filter",
        interruptedReason: extResult?.interruptedReason,
        incompleteReason: accumulator.incompleteReason,
        extensionResponseMetadata: extResult?.responseMetadata,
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
        case .extensionReasoningDelta(let text):
          .reasoning(entryKey: "reasoning_ext", text: text)
        case .extensionTextDelta(let text):
          .text(entryKey: structuredEntryKey ?? "resp_ext", text: text)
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
      if accumulator.hasRewrittenSnapshotText {
        guard !accumulator.extraExtensionText.isEmpty else { return [] }
        return [
          .init(entryKey: structuredEntryKey ?? "resp_ext", text: accumulator.extraExtensionText, metadata: base)
        ]
      }
      var messages = records.compactMap { item -> OpenAINormalizedMessage? in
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
        accumulator.lastRewrittenTextSlotIndex == nil,
        messages.isEmpty || (accumulator.usesEnvelope && messages.allSatisfy({ $0.text.allSatisfy(\.isWhitespace) }))
      {
        messages = [.init(entryKey: "resp_fallback", text: accumulator.fallbackOutputText, metadata: base)]
      }
      if !accumulator.extraExtensionText.isEmpty {
        messages.append(
          .init(entryKey: structuredEntryKey ?? "resp_ext", text: accumulator.extraExtensionText, metadata: base)
        )
      }
      return messages
    }
  }
}

extension RemoteEndpoint where API == OpenAIAPI {
  /// Creates an official OpenAI Responses `LanguageModel` targeting this endpoint.
  ///
  /// The `configure` closure receives a `RemoteModelConfiguration` seeded with
  /// ``OpenAIResponsesModel/Options/default`` and forwards ``OpenAIResponsesModel/Options``
  /// properties via `@dynamicMemberLookup`.
  public func responsesModel(
    id: String,
    support: ModelSupport = .openAIResponses,
    hostedTools: [OpenAIResponsesModel.HostedTool] = [],
    configure: (inout RemoteModelConfiguration<OpenAIResponsesModel.Options>) -> Void = { _ in },
  ) -> OpenAIResponsesModel {
    var configuration = RemoteModelConfiguration(options: OpenAIResponsesModel.Options.default)
    configure(&configuration)
    return OpenAIResponsesModel(
      id: id,
      endpoint: self,
      support: support,
      hostedTools: hostedTools,
      options: configuration.options,
      tokenUsageObserver: configuration.tokenUsageObserver,
      wireExtension: nil,
    )
  }
}
