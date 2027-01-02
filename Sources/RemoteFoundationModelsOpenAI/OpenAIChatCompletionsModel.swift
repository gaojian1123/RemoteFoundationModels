public import Foundation
public import FoundationModels
public import RemoteFoundationModelsCore
public import UniformTypeIdentifiers

/// Remote `LanguageModel` targeting the OpenAI Chat Completions wire protocol (`POST .../chat/completions`).
public struct OpenAIChatCompletionsModel: LanguageModel, Sendable {
  /// Stateless `LanguageModelExecutor` for `OpenAIChatCompletionsModel`.
  public struct Executor: LanguageModelExecutor, Sendable {
    /// Opaque, keyless `Sendable & Hashable` executor configuration obtained from
    /// ``OpenAIChatCompletionsModel/executorConfiguration``.
    public struct Configuration: Sendable, Hashable {
      let executorURL: URL
      let id: String
      let support: ModelSupport
      let options: Options
      let wireExtension: AnyOpenAICompatibleExtension?
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = OpenAIChatCompletionsModel

    let configuration: Configuration

    /// Creates and validates an executor from a model's opaque configuration.
    ///
    /// - Throws: `RemoteModelError.invalidConfiguration(message:)` if
    ///   the model identifier or configured audio voice is blank, or gateway options are invalid.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(modelID: configuration.id)
      try configuration.options.audio?.validate()
      try configuration.wireExtension?.base.validateConfiguration(modelID: configuration.id)
      self.configuration = configuration
    }

    /// Streams a generation request to the Chat Completions endpoint and emits results into `channel`.
    ///
    /// Top-K sampling and seeds larger than `Int64.max` are rejected before authentication.
    public nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: OpenAIChatCompletionsModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      try Task.checkCancellation()
      let controls = try TurnControls.decode(from: request.metadata) ?? .init()
      if case .set(let audio) = controls.audio {
        try audio.validate(asRequestError: true)
      }
      try await model.turnDriver(using: configuration, controls: controls).execute(
        request: request, streamingInto: channel,
      )
    }
  }

  /// Model identifier at the remote endpoint.
  public let id: String
  let endpoint: OpenAIEndpoint
  /// Features, file inputs, and data outputs, defaulting to `ModelSupport.openAIChatCompletions`.
  public let support: ModelSupport
  /// Chat Completions protocol options.
  public let options: Options
  /// Capabilities declared to `FoundationModels` by `ModelSupport`.
  public let capabilities: LanguageModelCapabilities
  private let tokenUsageObserver: TokenUsageObserver?
  private let wireExtension: AnyOpenAICompatibleExtension?
  private let responseMetadataObserver: OpenAIResponseMetadataObserver?

  /// Pure-value executor configuration required by `LanguageModel`.
  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(
      executorURL: endpoint.openAIRoutes.chatCompletions.executorURL, id: id,
      support: support, options: options, wireExtension: wireExtension,
    )
  }

  /// The caller-provided, opaque API prefix configured on the originating endpoint.
  public var baseURL: URL {
    endpoint.baseURL
  }

  /// The supplied API prefix with `chat/completions` appended.
  public var endpointURL: URL {
    endpoint.openAIRoutes.chatCompletions.url
  }

  package init(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
    wireExtension: AnyOpenAICompatibleExtension?,
    responseMetadataObserver: OpenAIResponseMetadataObserver? = nil,
  ) {
    self.id = id
    self.endpoint = endpoint
    self.support = support
    self.options = options
    self.capabilities = support.declaredCapabilities
    self.tokenUsageObserver = tokenUsageObserver
    self.wireExtension = wireExtension
    self.responseMetadataObserver = responseMetadataObserver
  }

  /// Returns the attached `OpenAICompatibleExtension` if it matches `type`, or `nil` on official instances.
  package func compatibleExtension<E: OpenAICompatibleExtension>(as type: E.Type) -> E? {
    wireExtension?.as(type)
  }

  /// Reports whether this type can be encoded in a Chat Completions prompt.
  ///
  /// Images require `.vision`. Declare UTF-8 text files, documents, and WAV/MP3 audio in
  /// `ModelSupport.fileInputs`. This doesn't check server support. Tool results can contain text only.
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
    BridgedGenerationRequest.supportsDataAttachmentType(
      type, support: support, audioPolicy: .openAIChat,
    )
  }

  /// Reports whether this model accepts emitting a `Transcript.DataEntry` of `type`.
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataEntryType(_ type: UTType) async throws -> Bool {
    support.supportsDataEntryType(type)
  }

  // MARK: - Protocol Dialect & Turn Driver

  private func turnDriver(using configuration: Executor.Configuration, controls: TurnControls) -> OpenAITurnDriver<
    Dialect
  > {
    // The encoder and every retry's decoder must use the same per-turn voice and format.
    var options = configuration.options
    options.audio = controls.audio.resolved(over: options.audio)
    options.webSearch = controls.webSearch.resolved(over: options.webSearch)
    return OpenAITurnDriver(
      configuration: OpenAITurnDriverConfiguration(
        executorURL: configuration.executorURL,
        runtimeURL: endpointURL,
        modelID: configuration.id,
        endpoint: endpoint,
        support: configuration.support,
        execution: options.execution,
        imageEncoding: options.imageEncoding,
        reasoningScope: nil,
        structuredOutput: options.structuredOutput,
        toolSchema: options.tools.schema,
        tokenUsageObserver: tokenUsageObserver,
        wireExtension: configuration.wireExtension,
        responseMetadataObserver: responseMetadataObserver,
      ),
      dialect: Dialect(
        id: configuration.id, options: options, toolChoice: controls.toolChoice,
        wireExtension: configuration.wireExtension,
      ),
    )
  }

  struct Dialect: OpenAIProtocolDialect {
    static let supportsToolMedia = false
    static let audioInputPolicy = BridgedGenerationRequest.AudioInputPolicy.openAIChat
    let id: String
    let options: Options
    let toolChoice: TurnControls.ToolChoice?
    let wireExtension: AnyOpenAICompatibleExtension?

    var protocolID: String { "chat_completions" }
    var roundPrefixTag: String { "c" }

    func buildRequest(context: OpenAIRequestBuildContext) throws -> OpenAIBuiltRequest {
      try OpenAIChatCompletionsModel.buildRequest(context: context, dialect: self)
    }

    func makeTurnDecoder(output: PreparedGenerationSchema?) -> TurnDecoder {
      TurnDecoder(
        requestedAudio: options.audio,
        suppressesCitationOffsets: output != nil,
        streamExtension: wireExtension?.base.makeStreamExtension(wireProtocol: .chatCompletions),
      )
    }
  }

  struct TurnDecoder: OpenAITurnDecoder {
    private var accumulator: OpenAIChatSSEAccumulator
    private var streamExtension: (any OpenAIStreamExtension)?
    private let requestedAudio: AudioOutput?
    private let suppressesCitationOffsets: Bool

    // A server can send usage before [DONE] even if a gateway extension omitted stream_options.
    var isTerminal: Bool {
      accumulator.seenDoneSentinel || accumulator.receivedFinalUsage
    }

    var isCompletedForFlush: Bool {
      (accumulator.seenDoneSentinel || accumulator.finishReason != nil) && accumulator.allowsTerminalFlush
    }

    init(
      requestedAudio: AudioOutput? = nil,
      suppressesCitationOffsets: Bool = false,
      streamExtension: (any OpenAIStreamExtension)? = nil,
    ) {
      self.accumulator = OpenAIChatSSEAccumulator(
        isStructuredOutput: suppressesCitationOffsets, expectsAudio: requestedAudio != nil,
      )
      self.streamExtension = streamExtension
      self.requestedAudio = requestedAudio
      self.suppressesCitationOffsets = suppressesCitationOffsets
    }

    mutating func ingestSSEEvent(_ event: SSEEvent, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.process(event: event, streamExtension: &streamExtension)
      try throwIfAccumulatedError(attempt: attempt)
      return Self.mapEmissions(emissions)
    }

    mutating func finishSSE() -> [OpenAITurnDelta] {
      Self.mapEmissions(accumulator.finish(streamExtension: &streamExtension))
    }

    mutating func ingestUnaryJSON(_ root: JSONObject, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.ingestNonStreamingJSON(root, streamExtension: &streamExtension)
      try throwIfAccumulatedError(attempt: attempt)
      return Self.mapEmissions(emissions)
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
      let prematureEOFMessage: String? =
        (isStreaming && !accumulator.seenDoneSentinel && accumulator.finishReason == nil)
        ? "Chat Completions stream ended unexpectedly without [DONE] or finish_reason."
        : nil

      let extResult = streamExtension?.finalize()
      let effectiveOrigin = OpenAIReplayOrigin.effectiveOrigin(
        resolvedEndpoint: resolvedEndpoint,
        protocolID: protocolID,
        servedModelID: extResult?.servedModelID,
        wireExtension: wireExtension,
      )

      let reasoningItems: [OpenAINormalizedReasoningItem]
      if let extResult {
        var reasoningMeta: [String: any ConvertibleToGeneratedContent & Sendable] = [:]
        for (key, value) in extResult.reasoningReplayMetadata where !value.isEmpty {
          reasoningMeta[key] = value
        }
        let signature = extResult.reasoningSignature.flatMap { $0.isEmpty ? nil : $0 }
        if !reasoningMeta.isEmpty || signature != nil {
          reasoningMeta[OpenAIReplayMetadata.origin] = effectiveOrigin
          reasoningMeta[OpenAIReplayMetadata.wireKind] = "chat_reasoning"
          reasoningItems = [
            OpenAINormalizedReasoningItem(
              entryKey: "reasoning",
              visibleText: "",
              signature: signature,
              metadata: reasoningMeta,
            )
          ]
        } else {
          reasoningItems = []
        }
      } else {
        reasoningItems = []
      }

      let toolCalls = accumulator.toolCallAssembler.finalize().map { call in
        let arguments = call.arguments.trimmed
        var callMeta: [String: any ConvertibleToGeneratedContent & Sendable] = [:]
        if let extResult, let extCallMeta = extResult.toolCallReplayMetadata[call.place] {
          for (key, value) in extCallMeta where !value.isEmpty {
            callMeta[key] = value
          }
        }
        callMeta[OpenAIReplayMetadata.origin] = effectiveOrigin
        callMeta[OpenAIReplayMetadata.wireKind] = "chat_tool_call"
        callMeta[OpenAIReplayMetadata.rawArguments] = arguments
        return OpenAINormalizedToolCall(
          callID: call.id,
          name: call.name,
          arguments: arguments,
          metadata: callMeta,
          corruptionDetail: call.arguments.corruptionDetail,
        )
      }

      var dataEntries: [OpenAINormalizedDataEntry] = []
      let unfinishedAudio = accumulator.hasUnfinishedAudio
      let audioBytes = unfinishedAudio ? nil : accumulator.finalizedAudioBytes()
      if let requestedAudio, let audioBytes, !audioBytes.isEmpty {
        let format = requestedAudio.format.outputFormat
        var meta = JSONObject([
          (OpenAIReplayMetadata.origin, .string(effectiveOrigin)),
          (OpenAIReplayMetadata.wireKind, .string("chat_audio")),
        ])
        if !accumulator.audioTranscript.isEmpty {
          meta["transcript"] = .string(accumulator.audioTranscript)
        }
        if let audioID = accumulator.audioID, !audioID.isEmpty {
          meta["audioID"] = .string(audioID)
        }
        if let expiresAt = accumulator.audioExpiresAt {
          meta["expiresAt"] = .integer(expiresAt)
        }
        meta["voice"] = .string(requestedAudio.voice)
        if format == .linearPCM {
          meta["sampleRate"] = .integer(24_000)
          meta["channels"] = .integer(1)
          meta["bitsPerSample"] = .integer(16)
        }
        let audioEntry = CapturedDataEntry(
          id: accumulator.audioID ?? "\(roundPrefix)_audio",
          contentTypeIdentifier: format.utTypeIdentifier,
          content: audioBytes,
          metadataJSON: meta.encodedString(),
        )
        dataEntries.append(.init(entryKey: "audio", entry: audioEntry, isFinalMedia: true))
      }

      if !accumulator.annotations.isEmpty,
        let citations = OpenAIResponsesDataEntryBuilder.makeCitations(
          from: accumulator.annotations,
          responseText: accumulator.answerText,
          responseEntryID: "\(roundPrefix)_response",
          suppressesOffsets: suppressesCitationOffsets || accumulator.rewroteMessageContent,
        )
      {
        dataEntries.append(.init(entryKey: "citations", entry: citations))
      }

      let mediaCorruptionDetail: String?
      if accumulator.hasUnexpectedAudio {
        mediaCorruptionDetail = "Chat Completions returned audio without a requested audio format."
      } else if audioBytes == nil, !unfinishedAudio {
        mediaCorruptionDetail = "Invalid Base64 in Chat Completions audio."
      } else {
        mediaCorruptionDetail = nil
      }
      return OpenAINormalizedTurn(
        prematureEOFMessage: prematureEOFMessage,
        usage: accumulator.usage ?? .zero,
        reasoningItems: reasoningItems,
        toolCalls: toolCalls,
        messages: [.init(entryKey: "response", text: accumulator.answerText)],
        dataEntries: dataEntries,
        mediaCorruptionDetail: mediaCorruptionDetail,
        hasUnfinishedMedia: unfinishedAudio,
        refusalText: accumulator.refusalText.isEmpty ? nil : accumulator.refusalText,
        isContentFiltered: accumulator.finishReason == "content_filter",
        interruptedReason: accumulator.extensionInterruptedReason ?? extResult?.interruptedReason,
        incompleteReason: accumulator.incompleteReason,
        extensionResponseMetadata: extResult?.responseMetadata,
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
  }
}

extension RemoteEndpoint where API == OpenAIAPI {
  /// Creates an official OpenAI Chat Completions `LanguageModel` targeting this endpoint.
  ///
  /// The `configure` closure receives a `RemoteModelConfiguration` seeded with
  /// ``OpenAIChatCompletionsModel/Options/default`` and forwards ``OpenAIChatCompletionsModel/Options``
  /// properties via `@dynamicMemberLookup`.
  public func chatModel(
    id: String,
    support: ModelSupport = .openAIChatCompletions,
    configure: (inout RemoteModelConfiguration<OpenAIChatCompletionsModel.Options>) -> Void = { _ in },
  ) -> OpenAIChatCompletionsModel {
    var configuration = RemoteModelConfiguration(options: OpenAIChatCompletionsModel.Options.default)
    configure(&configuration)
    return OpenAIChatCompletionsModel(
      id: id,
      endpoint: self,
      support: support,
      options: configuration.options,
      tokenUsageObserver: configuration.tokenUsageObserver,
      wireExtension: nil,
    )
  }
}
