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
    ///   ``OpenAIChatCompletionsModel/id`` is empty or whitespace-only.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(modelID: configuration.id)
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
      try await model.turnDriver(using: configuration).execute(request: request, streamingInto: channel)
    }
  }

  /// Model identifier at the remote endpoint.
  public let id: String
  /// Remote endpoint used for inference.
  public let endpoint: OpenAIEndpoint
  /// Features and file inputs, defaulting to `ModelSupport.openAIChatCompletions`.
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
      executorURL: endpoint.api.chatCompletions.executorURL, id: id,
      support: support, options: options, wireExtension: wireExtension,
    )
  }

  /// The supplied API prefix with `chat/completions` appended.
  public var endpointURL: URL {
    endpoint.api.chatCompletions.url
  }

  /// Creates a remote OpenAI Chat Completions `LanguageModel`.
  public init(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.init(
      id: id,
      endpoint: endpoint,
      support: support,
      options: options,
      tokenUsageObserver: tokenUsageObserver,
      wireExtension: nil,
      responseMetadataObserver: nil,
    )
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
        reasoningScope: options.reasoningReplay.scope,
        structuredOutput: options.structuredOutput,
        toolSchema: options.tools.schema,
        tokenUsageObserver: tokenUsageObserver,
        wireExtension: configuration.wireExtension,
        responseMetadataObserver: responseMetadataObserver,
      ),
      dialect: Dialect(configuration: configuration),
    )
  }

  struct Dialect: OpenAIProtocolDialect {
    static let supportsToolMedia = false
    static let audioInputPolicy = BridgedGenerationRequest.AudioInputPolicy.openAIChat
    let configuration: Executor.Configuration

    var wireProtocol: OpenAIWireProtocol { .chatCompletions }
    var protocolID: String { "chat_completions" }
    var roundPrefixTag: String { "c" }

    func buildRequest(context: OpenAIRequestBuildContext) throws -> OpenAIBuiltRequest {
      try OpenAIChatCompletionsModel.buildRequest(context: context, configuration: configuration)
    }

    func makeTurnDecoder(output: PreparedGenerationSchema?) -> TurnDecoder {
      TurnDecoder(
        extractsTaggedReasoning: configuration.options.compatibility.extractsTaggedReasoning,
        requestedAudio: configuration.options.audio,
        suppressesCitationOffsets: output != nil,
        usesExtension: configuration.wireExtension != nil,
        streamExtension: configuration.wireExtension?.base.makeStreamExtension(wireProtocol: .chatCompletions),
      )
    }
  }

  struct TurnDecoder: OpenAITurnDecoder {
    private var accumulator: OpenAIChatSSEAccumulator
    private var streamExtension: (any OpenAIStreamExtension)?
    private let usesExtension: Bool
    private let requestedAudio: AudioOutput?
    private let suppressesCitationOffsets: Bool

    // A gateway can send usage before [DONE] even if the request did not ask for it.
    var isTerminal: Bool {
      accumulator.seenDoneSentinel || accumulator.receivedFinalUsage
    }

    init(
      extractsTaggedReasoning: Bool,
      requestedAudio: AudioOutput? = nil,
      suppressesCitationOffsets: Bool = false,
      usesExtension: Bool = false,
      streamExtension: (any OpenAIStreamExtension)? = nil,
    ) {
      self.accumulator = OpenAIChatSSEAccumulator(
        extractsTaggedReasoning: extractsTaggedReasoning,
        delegatesReasoningToExtension: usesExtension,
      )
      self.streamExtension = streamExtension
      self.usesExtension = usesExtension
      self.requestedAudio = requestedAudio
      self.suppressesCitationOffsets = suppressesCitationOffsets
    }

    mutating func ingestSSEEvent(_ event: SSEEvent, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.process(event: event, streamExtension: &streamExtension)
      if let errorPayload = accumulator.wireErrorPayload {
        throw attempt.decodeEmbeddedError(from: errorPayload)
      }
      return Self.mapEmissions(emissions)
    }

    mutating func finishSSE() -> [OpenAITurnDelta] {
      Self.mapEmissions(accumulator.finish(streamExtension: &streamExtension))
    }

    mutating func ingestUnaryJSON(_ root: JSONObject, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta] {
      let emissions = accumulator.ingestNonStreamingJSON(root, streamExtension: &streamExtension)
      if let errorPayload = accumulator.wireErrorPayload {
        throw attempt.decodeEmbeddedError(from: errorPayload)
      }
      return Self.mapEmissions(emissions)
    }

    func finalize(
      isStreaming: Bool,
      resolvedEndpoint: ResolvedInferenceEndpoint,
      protocolID: String,
      roundPrefix: String,
      didEmitResponseText: Bool,
    ) -> OpenAINormalizedTurn {
      let prematureEOFMessage: String? =
        (isStreaming && !accumulator.seenDoneSentinel && accumulator.finishReason == nil)
        ? "Chat Completions stream ended unexpectedly without [DONE] or finish_reason."
        : nil

      let extResult = streamExtension?.finalize()
      let effectiveOrigin: String
      if let served = extResult?.servedModelID?.trimmingCharacters(in: .whitespacesAndNewlines), !served.isEmpty {
        effectiveOrigin = EndpointURLResolver.makeCanonicalOrigin(
          endpointURL: resolvedEndpoint.url,
          protocolID: protocolID,
          modelID: served,
        )
      } else {
        effectiveOrigin = resolvedEndpoint.canonicalOrigin
      }

      let reasoningItems: [OpenAINormalizedReasoningItem]
      if usesExtension {
        var reasoningMeta: [String: any ConvertibleToGeneratedContent & Sendable] = [:]
        if let extMeta = extResult?.reasoningReplayMetadata {
          for (key, value) in extMeta where !value.isEmpty {
            reasoningMeta[key] = value
          }
        }
        let signature = extResult?.reasoningSignature.flatMap { $0.isEmpty ? nil : $0 }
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
        let reasoningMeta = Self.buildReasoningMetadata(from: accumulator, origin: effectiveOrigin)
        let signature = accumulator.messageGoogleThoughtSignature.flatMap { $0.isEmpty ? nil : Data($0.utf8) }
        reasoningItems =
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
      }

      let toolCalls = accumulator.toolCallAssembler.finalize().map { call in
        let arguments = call.arguments.trimmed
        var callMeta: [String: any ConvertibleToGeneratedContent & Sendable] = [:]
        if usesExtension {
          let slot = OpenAIToolCallSlot(index: call.place.index, order: call.place.order)
          if let extCallMeta = extResult?.toolCallReplayMetadata[slot] {
            for (key, value) in extCallMeta where !value.isEmpty {
              callMeta[key] = value
            }
          }
        } else if let sig = call.googleThoughtSignature, !sig.isEmpty {
          callMeta[OpenAIReplayMetadata.googleThoughtSignature] = sig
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
      let audioBytes = accumulator.finalizedAudioBytes()
      if !audioBytes.isEmpty {
        let format = requestedAudio?.format.outputFormat ?? .wav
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
        if let voice = requestedAudio?.voice, !voice.isEmpty {
          meta["voice"] = .string(voice)
        }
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
          suppressesOffsets: suppressesCitationOffsets,
        )
      {
        dataEntries.append(.init(entryKey: "citations", entry: citations))
      }

      return OpenAINormalizedTurn(
        prematureEOFMessage: prematureEOFMessage,
        usage: accumulator.usage ?? .zero,
        reasoningItems: reasoningItems,
        toolCalls: toolCalls,
        messages: [.init(entryKey: "response", text: accumulator.answerText)],
        dataEntries: dataEntries,
        refusalText: accumulator.refusalText.isEmpty ? nil : accumulator.refusalText,
        isContentFiltered: accumulator.finishReason == "content_filter",
        incompleteReason: accumulator.finishReason.flatMap { $0 == "length" || $0 == "incomplete" ? $0 : nil },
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
