import Foundation
import FoundationModels

/// Outbound OpenAI HTTP request paired with feature flags used by adaptive compatibility downgrade rules.
struct OpenAIBuiltRequest: Sendable {
  var httpRequest: HTTPRequest
  var sseIdleTimeout: Duration?
  var features: OpenAISentRequestFeatures
}

/// Immutable per-attempt context passed into `OpenAIProtocolDialect.buildRequest(context:)`.
struct OpenAIRequestBuildContext: Sendable {
  var endpointURL: URL
  var origin: String
  var authHeaders: ResolvedAuthenticationHeaders
  var capabilities: OpenAICompatibilityCapabilities
  var structuredTier: PreparedGenerationSchema.Tier?
  var bridged: BridgedGenerationRequest
  var preparedSchemas: PreparedTurnSchemas
}

/// Incremental delta yielded by an `OpenAITurnDecoder` during SSE or unary JSON ingestion.
enum OpenAITurnDelta: Sendable, Equatable {
  case reasoning(entryKey: String, text: String)
  case text(entryKey: String, text: String)
}

/// Protocol-normalized reasoning item ready for channel finalization and replay metadata persistence.
struct OpenAINormalizedReasoningItem: Sendable {
  var entryKey: String
  var visibleText: String
  var signature: Data?
  var metadata: [String: any ConvertibleToGeneratedContent & Sendable]
}

/// Protocol-normalized tool call ready for JSON validation and channel emission.
struct OpenAINormalizedToolCall: Sendable {
  var callID: String
  var name: String
  var arguments: String
  var metadata: [String: any ConvertibleToGeneratedContent & Sendable]
  var corruptionDetail: String?
}

/// Protocol-normalized turn snapshot produced by `OpenAITurnDecoder.finalize(isStreaming:origin:attempt:)`.
struct OpenAINormalizedTurn: Sendable {
  var wireError: RemoteHTTPFailure?
  var prematureEOFMessage: String?
  var usage: RemoteTokenUsage
  var reasoningItems: [OpenAINormalizedReasoningItem]
  var toolCalls: [OpenAINormalizedToolCall]
  var responseText: String
  var defaultResponseEntryKey: String
  var responseMetadata: [String: any ConvertibleToGeneratedContent & Sendable]
  var refusalText: String?
  var isContentFiltered: Bool
  var incompleteReason: String?
}

/// Stateful per-attempt wire decoder turning SSE events or unary JSON into `OpenAITurnDelta`s
/// and a final `OpenAINormalizedTurn`.
protocol OpenAITurnDecoder: Sendable {
  mutating func ingestSSEEvent(_ event: SSEEvent) -> [OpenAITurnDelta]
  mutating func finishSSE() -> [OpenAITurnDelta]
  mutating func ingestUnaryJSON(_ root: JSONObject) -> [OpenAITurnDelta]
  func finalize(isStreaming: Bool, origin: String, attempt: RemoteHTTPAttempt) -> OpenAINormalizedTurn
}

/// Minimal 2-operation protocol seam separating OpenAI Chat Completions and Responses dialects
/// from the shared turn execution driver.
protocol OpenAIProtocolDialect: Sendable {
  associatedtype Decoder: OpenAITurnDecoder

  var endpointTarget: InferenceEndpointTarget { get }
  var roundPrefixTag: String { get }

  func buildRequest(context: OpenAIRequestBuildContext) throws -> OpenAIBuiltRequest
  func makeTurnDecoder(request: LanguageModelExecutorGenerationRequest) -> Decoder
}

/// Configuration bundle driving a single `OpenAITurnDriver` execution.
struct OpenAITurnDriverConfiguration: Sendable {
  var baseURL: URL
  var modelID: String
  var capabilities: LanguageModelCapabilities
  var imageEncoding: ImageEncoding
  var pdfAttachments: PDFAttachmentOptions?
  var replaysPriorTurnReasoning: Bool
  var retryPolicy: RetryPolicy
  var compatibilityPolicy: CompatibilityPolicy
  var allowsPortableSchemaFallback: Bool
  var allowsJSONObjectFallback: Bool
  var authentication: RemoteAuthentication
  var transport: any HTTPTransport
  var outboundRequestObserver: OutboundRequestObserver?
  var compatibilityEventObserver: CompatibilityEventObserver?
  var tokenUsageObserver: TokenUsageObserver?
  var adaptiveState: OpenAIAdaptiveStateBox
}

/// Deep shared execution driver for OpenAI Chat Completions and Responses protocols.
///
/// Prepares endpoint resolution, `BridgedGenerationRequest`, L3 capability pre-gating, and
/// `PreparedTurnSchemas` once per turn, then drives `RemoteHTTPClient`, `GenerationChannelSink`,
/// unified L2 deferred reasoning, adaptive L1/L2/L3 & Tier 1/2/3 retries, and turn finalization.
struct OpenAITurnDriver<Dialect: OpenAIProtocolDialect>: Sendable {
  private enum AttemptOutcome: Sendable {
    case completed
    case corruptedStreamingToolCall(reason: String)
  }

  private struct DeferredReasoningChunk: Sendable {
    var entryKey: String
    var text: String
  }

  private static var maxAdaptiveAttempts: Int { 8 }

  let configuration: OpenAITurnDriverConfiguration
  let dialect: Dialect

  nonisolated(nonsending) func execute(
    request: LanguageModelExecutorGenerationRequest,
    streamingInto channel: LanguageModelExecutorGenerationChannel,
  ) async throws {
    try Task.checkCancellation()

    // 1. Validate and resolve inference endpoint + unified resolved-endpoint canonical origin once.
    let resolvedEndpoint = try EndpointURLResolver.resolveInference(
      baseURL: configuration.baseURL,
      target: dialect.endpointTarget,
      modelID: configuration.modelID,
    )

    // 2. Normalize transcript, tool pairing, image/PDF attachments, and options once per turn.
    let bridged = try BridgedGenerationRequest(
      request,
      imageEncoding: configuration.imageEncoding,
      pdfAttachments: configuration.pdfAttachments,
      capabilities: configuration.capabilities,
      replaysPriorTurnReasoning: configuration.replaysPriorTurnReasoning,
    )

    // 3. L3 pre-gate: zero HTTP calls when tool calling is pre-configured or latched `.unsupported`.
    if bridged.options.hasActiveTools && configuration.adaptiveState.snapshot().toolCalling == .unsupported {
      throw LanguageModelError.unsupportedCapability(
        .init(
          capability: .toolCalling,
          debugDescription: "Tool calling is marked unsupported for this endpoint.",
        )
      )
    }

    // 4. Prepare output and tool JSON Schemas once per turn for zero-repeat reuse across attempts.
    let preparedSchemas = try PreparedTurnSchemas(
      schema: bridged.schema,
      tools: bridged.options.effectiveTools,
    )

    let authHeaders = try await configuration.authentication.resolvedHeaders(style: .bearer)
    let httpClient = RemoteHTTPClient(
      transport: configuration.transport,
      retryPolicy: configuration.retryPolicy,
      outboundRequestObserver: configuration.outboundRequestObserver,
    )
    let sink = GenerationChannelSink(channel: channel)

    let maxAttempts: Int
    if configuration.compatibilityPolicy == .adaptive {
      maxAttempts = Self.maxAdaptiveAttempts
    } else {
      maxAttempts =
        1
        + (configuration.allowsPortableSchemaFallback ? 1 : 0)
        + (configuration.allowsJSONObjectFallback ? 1 : 0)
    }

    var usedPortableSchemaFallback = false

    for _ in 0..<maxAttempts {
      try Task.checkCancellation()

      let caps = configuration.adaptiveState.snapshot()
      // Re-check L3 on every retry in case a concurrent session latched `.unsupported` mid-flight.
      if bridged.options.hasActiveTools && caps.toolCalling == .unsupported {
        throw LanguageModelError.unsupportedCapability(
          .init(
            capability: .toolCalling,
            debugDescription: "Tool calling is marked unsupported for this endpoint.",
          )
        )
      }
      let structuredTier: PreparedGenerationSchema.Tier?
      if preparedSchemas.output != nil {
        if caps.usesJSONObjectStructuredOutput {
          structuredTier = .jsonObject
        } else if usedPortableSchemaFallback {
          structuredTier = .portable
        } else {
          structuredTier = .strict
        }
      } else {
        structuredTier = nil
      }

      let buildContext = OpenAIRequestBuildContext(
        endpointURL: resolvedEndpoint.url,
        origin: resolvedEndpoint.canonicalOrigin,
        authHeaders: authHeaders,
        capabilities: caps,
        structuredTier: structuredTier,
        bridged: bridged,
        preparedSchemas: preparedSchemas,
      )
      let built = try dialect.buildRequest(context: buildContext)
      let roundPrefix =
        "\(request.id.uuidString)_\(dialect.roundPrefixTag)\(request.transcript.count)_\(UUID().uuidString.prefix(8))"

      let outcome: AttemptOutcome
      do {
        let deliveryMode: RemoteHTTPClient.DeliveryMode =
          built.features.streaming ? .sseWithJSONFallback : .buffered
        outcome = try await httpClient.stream(
          built.httpRequest,
          mode: deliveryMode,
          sseIdleTimeout: built.sseIdleTimeout,
          hasImageAttachments: bridged.hasImageAttachments,
          hasPDFAttachments: bridged.hasPDFAttachments,
          initiallyCommitted: sink.hasCommittedOutput,
        ) { delivery, attempt in
          try await sink.withCommitObserver({ attempt.markCommitted() }) {
            try await consumeDelivery(
              delivery,
              attempt: attempt,
              roundPrefix: roundPrefix,
              origin: resolvedEndpoint.canonicalOrigin,
              request: request,
              bridged: bridged,
              preparedSchemas: preparedSchemas,
              structuredTier: structuredTier,
              sink: sink,
            )
          }
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch let failure as RemoteHTTPFailure {
        guard !failure.hadCommittedOutput, let statusCode = failure.statusCode else {
          throw failure.toFoundationModelsError()
        }
        let action = OpenAICompatibilityClassifier.evaluateHTTPFailure(
          statusCode: statusCode,
          providerCode: failure.providerCode,
          message: failure.message,
          sent: built.features,
          policy: configuration.compatibilityPolicy,
          stateBox: configuration.adaptiveState,
        )
        switch action {
        case .retryWithPortableSchema(let reason):
          guard configuration.allowsPortableSchemaFallback, !usedPortableSchemaFallback else {
            throw failure.toFoundationModelsError()
          }
          usedPortableSchemaFallback = true
          configuration.compatibilityEventObserver?(.downgradedStructuredOutputToPortableSchema(reason: reason))
          continue

        case .retryWithAdaptiveMutation(let event):
          if let event {
            configuration.compatibilityEventObserver?(event)
          }
          continue

        case .latchToolCallingUnsupported(let reason, let shouldNotify):
          if shouldNotify {
            configuration.compatibilityEventObserver?(.latchedToolCallingUnsupported(reason: reason))
          }
          throw LanguageModelError.unsupportedCapability(
            .init(
              capability: .toolCalling,
              debugDescription: "Endpoint does not support native tool calling: \(reason)",
            )
          )

        case .none:
          throw failure.toFoundationModelsError()
        }
      }

      switch outcome {
      case .completed:
        return

      case .corruptedStreamingToolCall(let reason):
        if configuration.compatibilityPolicy == .adaptive,
          built.features.streaming,
          built.features.tools,
          !sink.hasCommittedOutput
        {
          let changed = configuration.adaptiveState.update { state in
            guard state.toolStreaming != .nonStreamingTools else { return false }
            state.toolStreaming = .nonStreamingTools
            return true
          }
          if changed {
            configuration.compatibilityEventObserver?(.switchedToNonStreamingTools(reason: reason))
          }
          continue
        }
        throw RemoteModelError.incompatibleEndpoint(statusCode: 200, message: reason)
      }
    }

    throw RemoteModelError.incompatibleEndpoint(
      statusCode: nil,
      message:
        "Exceeded maximum adaptive compatibility attempts (\(Self.maxAdaptiveAttempts)) without achieving a compatible request.",
    )
  }

  // MARK: - Delivery Consumption & Unified L2 Deferred Reasoning

  private struct DeliveryEmissionState {
    let roundPrefix: String
    let suppressDirectTextStream: Bool
    var deferReasoning: Bool
    var deferredReasoning: [DeferredReasoningChunk] = []
    var streamedReasoningKeys: Set<String> = []
    var hasVisibleText = false
    let sink: GenerationChannelSink
  }

  private nonisolated(nonsending) func consumeDelivery(
    _ delivery: RemoteHTTPDelivery,
    attempt: RemoteHTTPAttempt,
    roundPrefix: String,
    origin: String,
    request: LanguageModelExecutorGenerationRequest,
    bridged: BridgedGenerationRequest,
    preparedSchemas: PreparedTurnSchemas,
    structuredTier: PreparedGenerationSchema.Tier?,
    sink: GenerationChannelSink,
  ) async throws -> AttemptOutcome {
    var decoder = dialect.makeTurnDecoder(request: request)
    let isStreaming = delivery.isSSE
    var emission = DeliveryEmissionState(
      roundPrefix: roundPrefix,
      suppressDirectTextStream: structuredTier == .jsonObject,
      deferReasoning: isStreaming
        && configuration.compatibilityPolicy == .adaptive
        && bridged.options.hasActiveTools,
      sink: sink,
    )

    switch delivery {
    case .sse(let eventStream):
      for try await event in eventStream {
        try Task.checkCancellation()
        try await dispatchDeltas(decoder.ingestSSEEvent(event), state: &emission)
      }
      // Mandatory post-loop cancellation check before emitting trailing/final events.
      try Task.checkCancellation()

      try await dispatchDeltas(decoder.finishSSE(), state: &emission)

    case .buffered(let response):
      let root: JSONObject
      do {
        root = try JSONObject.parse(response.body)
      } catch {
        throw RemoteModelError.incompatibleEndpoint(
          statusCode: 200,
          message: "Expected JSON object in OpenAI response: \(error.localizedDescription)",
        )
      }

      emission.deferReasoning = false
      try await dispatchDeltas(decoder.ingestUnaryJSON(root), state: &emission)
    }

    let turn = decoder.finalize(isStreaming: isStreaming, origin: origin, attempt: attempt)
    return try await finalizeTurn(
      turn,
      isStreaming: isStreaming,
      roundPrefix: roundPrefix,
      preparedSchemas: preparedSchemas,
      structuredTier: structuredTier,
      deferredReasoning: emission.deferredReasoning,
      streamedReasoningKeys: emission.streamedReasoningKeys,
      sink: sink,
    )
  }

  private nonisolated(nonsending) func dispatchDeltas(
    _ deltas: [OpenAITurnDelta],
    state: inout DeliveryEmissionState,
  ) async throws {
    for delta in deltas {
      try Task.checkCancellation()
      switch delta {
      case .reasoning(let entryKey, let text):
        guard !text.isEmpty else { continue }
        if state.deferReasoning && !state.hasVisibleText {
          state.deferredReasoning.append(DeferredReasoningChunk(entryKey: entryKey, text: text))
        } else {
          state.streamedReasoningKeys.insert(entryKey)
          await state.sink.appendReasoningText(text, entryID: "\(state.roundPrefix)_\(entryKey)")
        }

      case .text(let entryKey, let text):
        guard !state.suppressDirectTextStream, !text.isEmpty else { continue }
        if !state.deferredReasoning.isEmpty {
          await flushDeferredReasoning(
            state.deferredReasoning,
            roundPrefix: state.roundPrefix,
            streamedReasoningKeys: &state.streamedReasoningKeys,
            sink: state.sink,
          )
          state.deferredReasoning.removeAll(keepingCapacity: false)
        }
        state.hasVisibleText = true
        await state.sink.appendResponseText(text, entryID: "\(state.roundPrefix)_\(entryKey)")
      }
    }
  }

  private nonisolated(nonsending) func flushDeferredReasoning(
    _ chunks: [DeferredReasoningChunk],
    roundPrefix: String,
    streamedReasoningKeys: inout Set<String>,
    sink: GenerationChannelSink,
  ) async {
    var currentKey: String?
    var currentText = ""

    func emitCurrent() async {
      guard let key = currentKey, !currentText.isEmpty else { return }
      streamedReasoningKeys.insert(key)
      await sink.appendReasoningText(currentText, entryID: "\(roundPrefix)_\(key)")
      currentText.removeAll(keepingCapacity: true)
    }

    for chunk in chunks where !chunk.text.isEmpty {
      if currentKey == chunk.entryKey {
        currentText += chunk.text
      } else {
        await emitCurrent()
        currentKey = chunk.entryKey
        currentText = chunk.text
      }
    }
    await emitCurrent()
  }

  // MARK: - Unified Turn Finalization

  private nonisolated(nonsending) func finalizeTurn(
    _ turn: OpenAINormalizedTurn,
    isStreaming: Bool,
    roundPrefix: String,
    preparedSchemas: PreparedTurnSchemas,
    structuredTier: PreparedGenerationSchema.Tier?,
    deferredReasoning: [DeferredReasoningChunk],
    streamedReasoningKeys: Set<String>,
    sink: GenerationChannelSink,
  ) async throws -> AttemptOutcome {
    try Task.checkCancellation()

    // 1. Embedded wire error (pre-first-byte retryable errors rethrow `RemoteHTTPFailure` for RemoteHTTPClient).
    if let wireError = turn.wireError {
      if !sink.hasCommittedOutput && wireError.classification.isRetryable {
        throw wireError
      }
      throw wireError.toFoundationModelsError()
    }

    // 2. Premature EOF guard for streaming responses.
    if isStreaming, let prematureEOF = turn.prematureEOFMessage {
      throw RemoteModelError.streamInterrupted(message: prematureEOF)
    }

    // 3. Report token usage before validation so observers see usage even if schema validation fails.
    sink.notifyUsageObserver(turn.usage, observer: configuration.tokenUsageObserver)

    // 4. Validate ALL tool calls BEFORE flushing deferred reasoning or emitting tool events
    //    so `.adaptive` L2 non-streaming tool fallback triggers with zero prior channel events.
    if !turn.toolCalls.isEmpty {
      for call in turn.toolCalls {
        let isValid =
          !call.callID.isEmpty
          && !call.name.isEmpty
          && call.corruptionDetail == nil
          && JSONObject.isValidJSONObjectString(call.arguments)
          && (try? GeneratedContent(json: call.arguments)) != nil
        guard isValid else {
          let detail = call.corruptionDetail.map { " (\($0))" } ?? ""
          let reason =
            "Tool call '\(call.name)' (call_id='\(call.callID)') has invalid JSON object arguments\(detail)."
          if isStreaming {
            return .corruptedStreamingToolCall(reason: reason)
          }
          throw RemoteModelError.incompatibleEndpoint(statusCode: 200, message: reason)
        }
      }
    }

    // 5. Flush remaining deferred reasoning and backfill unstreamed reasoning text, signatures, and metadata.
    var emittedReasoningKeys = streamedReasoningKeys
    if !deferredReasoning.isEmpty {
      await flushDeferredReasoning(
        deferredReasoning,
        roundPrefix: roundPrefix,
        streamedReasoningKeys: &emittedReasoningKeys,
        sink: sink,
      )
    }

    for item in turn.reasoningItems {
      let entryID = "\(roundPrefix)_\(item.entryKey)"
      if !emittedReasoningKeys.contains(item.entryKey) && !item.visibleText.isEmpty {
        emittedReasoningKeys.insert(item.entryKey)
        await sink.appendReasoningText(item.visibleText, entryID: entryID)
      }
      if let signature = item.signature, !signature.isEmpty {
        await sink.updateReasoningSignature(signature, entryID: entryID)
      }
      if !item.metadata.isEmpty {
        await sink.updateReasoningMetadata(Self.erasedMetadata(item.metadata), entryID: entryID)
      }
    }

    // 6. Tool-call round takes precedence whenever tool calls were assembled.
    if !turn.toolCalls.isEmpty {
      let toolCallsEntryID = "\(roundPrefix)_tool_calls"
      for call in turn.toolCalls {
        await sink.emitToolCall(
          entryID: toolCallsEntryID,
          callID: call.callID,
          name: call.name,
          arguments: call.arguments,
          metadata: Self.erasedMetadata(call.metadata),
        )
      }
      await sink.attachUsage(turn.usage, preferToolCalls: true)
      return .completed
    }

    // 7. Refusal, content_filter, and incomplete guards.
    let rawText = turn.responseText
    let trimmedText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)

    if let refusal = turn.refusalText, !refusal.isEmpty, trimmedText.isEmpty {
      throw LanguageModelError.refusal(
        .init(
          explanation: refusal,
          debugDescription: "Model refused to respond: \(refusal)",
        )
      )
    }

    if turn.isContentFiltered && trimmedText.isEmpty {
      throw LanguageModelError.guardrailViolation(
        .init(debugDescription: "Response blocked by content_filter.")
      )
    }

    if let incompleteReason = turn.incompleteReason {
      if preparedSchemas.output != nil {
        throw GeneratedContent.ParsingError(
          rawContent: rawText,
          debugDescription: "Structured output was incomplete (reason: \(incompleteReason)).",
        )
      }
      if trimmedText.isEmpty && !sink.didEmitResponseText {
        throw RemoteModelError.streamInterrupted(
          message: "Response output incomplete without text (reason: \(incompleteReason))."
        )
      }
    }

    // 8. Structured output validation (including Tier 3 fence stripping and empty check) + emission.
    let tokenCount = max(1, turn.usage.outputTokens)
    if let preparedOutput = preparedSchemas.output {
      let tier = structuredTier ?? .strict
      let finalJSON = try preparedOutput.validateOutput(rawText, for: tier)
      let targetEntryID = sink.lastResponseEntryID ?? "\(roundPrefix)_\(turn.defaultResponseEntryKey)"
      if !sink.didEmitResponseText {
        await sink.appendResponseText(finalJSON, entryID: targetEntryID, tokenCount: tokenCount)
      } else if finalJSON != rawText {
        await sink.replaceResponseText(finalJSON, entryID: targetEntryID, tokenCount: tokenCount)
      }
    } else if !sink.didEmitResponseText && !rawText.isEmpty {
      let targetEntryID = "\(roundPrefix)_\(turn.defaultResponseEntryKey)"
      await sink.appendResponseText(rawText, entryID: targetEntryID, tokenCount: tokenCount)
    }

    // 9. Response replay metadata & final usage attachment.
    if let responseEntryID = sink.lastResponseEntryID, !turn.responseMetadata.isEmpty {
      await sink.updateResponseMetadata(Self.erasedMetadata(turn.responseMetadata), entryID: responseEntryID)
    }
    await sink.attachUsage(turn.usage, preferToolCalls: false)
    return .completed
  }

  private static func erasedMetadata(
    _ metadata: [String: any ConvertibleToGeneratedContent & Sendable]
  ) -> [String: any ConvertibleToGeneratedContent] {
    metadata.mapValues { $0 }
  }
}
