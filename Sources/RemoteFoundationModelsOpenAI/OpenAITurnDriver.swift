import Foundation
import FoundationModels
import RemoteFoundationModelsCore

/// Per-turn input to the dialect's request body encoder.
struct OpenAIRequestBuildContext: Sendable {
  let origin: String
  let bridged: BridgedGenerationRequest
  let preparedSchemas: PreparedTurnSchemas
  let schemaPolicy: OpenAISchemaPolicy
}

/// Incremental delta yielded by an `OpenAITurnDecoder` during SSE or unary JSON ingestion.
enum OpenAITurnDelta: Sendable, Equatable {
  case reasoning(entryKey: String, text: String)
  case text(entryKey: String, text: String)
  case dataEntry(entryKey: String, entry: CapturedDataEntry)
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

struct OpenAINormalizedMessage: Sendable {
  var entryKey: String
  var text: String
  var metadata: [String: any ConvertibleToGeneratedContent & Sendable] = [:]
}

/// Protocol-normalized top-level data entry ready for final channel upsert.
struct OpenAINormalizedDataEntry: Sendable, Equatable {
  var entryKey: String
  var entry: CapturedDataEntry
  var isFinalMedia: Bool = false
}

/// Protocol-normalized turn snapshot produced by `OpenAITurnDecoder`.
struct OpenAINormalizedTurn: Sendable {
  var prematureEOFMessage: String?
  var usage: RemoteTokenUsage
  var reasoningItems: [OpenAINormalizedReasoningItem]
  var toolCalls: [OpenAINormalizedToolCall]
  var messages: [OpenAINormalizedMessage]
  var dataEntries: [OpenAINormalizedDataEntry] = []
  var mediaCorruptionDetail: String?
  var hasUnfinishedMedia: Bool = false
  var refusalText: String?
  var isContentFiltered: Bool
  var interruptedReason: String? = nil
  var incompleteReason: String?
  var extensionResponseMetadata: (any Sendable)?
}

/// Stateful per-attempt wire decoder turning SSE events or unary JSON into `OpenAITurnDelta`s
/// and a final `OpenAINormalizedTurn`.
protocol OpenAITurnDecoder: Sendable {
  var isTerminal: Bool { get }
  var isCompletedForFlush: Bool { get }
  mutating func ingestSSEEvent(_ event: SSEEvent, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta]
  mutating func finishSSE() -> [OpenAITurnDelta]
  mutating func ingestUnaryJSON(_ root: JSONObject, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta]
  func finalize(
    isStreaming: Bool,
    resolvedEndpoint: ResolvedInferenceEndpoint,
    protocolID: String,
    roundPrefix: String,
    didEmitResponseText: Bool,
    wireExtension: AnyOpenAICompatibleExtension?,
  ) -> OpenAINormalizedTurn
}

/// Encoded request body paired with any per-turn local function allowlist from `TurnControls`.
struct OpenAIBuiltRequest: Sendable {
  var body: JSONObject
  let allowedFunctionNames: Set<String>?
  var commitsOnServerAcceptance: Bool = false
}

/// Minimal 2-operation protocol seam separating OpenAI Chat Completions and Responses dialects
/// from the shared turn execution driver.
protocol OpenAIProtocolDialect: Sendable {
  associatedtype Decoder: OpenAITurnDecoder

  static var supportsToolMedia: Bool { get }
  static var audioInputPolicy: BridgedGenerationRequest.AudioInputPolicy { get }
  var protocolID: String { get }
  var roundPrefixTag: String { get }

  func buildRequest(context: OpenAIRequestBuildContext) throws -> OpenAIBuiltRequest
  func makeTurnDecoder(output: PreparedGenerationSchema?) -> Decoder
}

/// Configuration bundle driving a single `OpenAITurnDriver` execution.
struct OpenAITurnDriverConfiguration: Sendable {
  var executorURL: URL
  var runtimeURL: URL
  var modelID: String
  var endpoint: OpenAIEndpoint
  var support: ModelSupport
  var execution: ExecutionPolicy
  var imageEncoding: ImageEncoding
  var reasoningScope: ReasoningReplayScope?
  var structuredOutput: OpenAIStructuredOutput
  var toolSchema: OpenAIJSONSchemaOptions
  var tokenUsageObserver: TokenUsageObserver?
  var wireExtension: AnyOpenAICompatibleExtension?
  var responseMetadataObserver: OpenAIResponseMetadataObserver?
  var defaultInferenceHeaders: [String: String] = [:]
}

/// Deep shared execution driver for OpenAI Chat Completions and Responses protocols.
///
/// Prepares endpoint resolution, `BridgedGenerationRequest`, and `PreparedTurnSchemas` once per turn,
/// then drives `RemoteHTTPClient`, `GenerationChannelSink`, and turn finalization.
struct OpenAITurnDriver<Dialect: OpenAIProtocolDialect>: Sendable {
  let configuration: OpenAITurnDriverConfiguration
  let dialect: Dialect

  nonisolated(nonsending) func execute(
    request: LanguageModelExecutorGenerationRequest,
    streamingInto channel: LanguageModelExecutorGenerationChannel,
  ) async throws {
    try Task.checkCancellation()

    // 1. Resolve inference endpoint + canonical origin once (Executor.init already validated config).
    let baseResolved = try EndpointURLResolver.resolveInference(
      executorURL: configuration.executorURL,
      runtimeURL: configuration.runtimeURL,
      protocolID: dialect.protocolID,
      modelID: configuration.modelID,
    )
    let resolvedEndpoint = ResolvedInferenceEndpoint(
      url: baseResolved.url,
      canonicalOrigin: OpenAIReplayOrigin.effectiveOrigin(
        endpointURL: baseResolved.url,
        protocolID: dialect.protocolID,
        modelID: configuration.modelID,
        wireExtension: configuration.wireExtension,
      ),
    )

    // 2. Normalize transcript, tool pairing, attachments, and options once per turn.
    let effectiveReasoningScope: ReasoningReplayScope?
    if let wireExtension = configuration.wireExtension {
      effectiveReasoningScope = wireExtension.base.effectiveReasoningScope(base: configuration.reasoningScope)
    } else {
      effectiveReasoningScope = configuration.reasoningScope
    }
    let bridged = try BridgedGenerationRequest(
      request,
      imageEncoding: configuration.imageEncoding,
      supportsToolMedia: Dialect.supportsToolMedia,
      support: configuration.support,
      reasoningScope: effectiveReasoningScope,
      audioPolicy: Dialect.audioInputPolicy,
    )
    if configuration.wireExtension == nil {
      let sampling = bridged.options.sampling
      if let temperature = sampling.temperature, !(0...2).contains(temperature) {
        throw RemoteModelError.invalidRequest(message: "OpenAI sampling temperature must be in 0...2.")
      }
      if let topP = sampling.topP, !(0...1).contains(topP) {
        throw RemoteModelError.invalidRequest(message: "OpenAI sampling probability threshold must be in 0...1.")
      }
    }

    // 3. Prepare output and tool JSON Schemas once per turn via resolved schema policy.
    let baseSchemaPolicy = OpenAISchemaPolicy(
      outputEncoding: configuration.structuredOutput.coreEncoding,
      toolEncoding: configuration.toolSchema.coreEncoding,
      wrapsNonObjectRoots: configuration.structuredOutput.wrapsNonObjectRoots,
    )
    let schemaPolicy = configuration.wireExtension?.base.schemaPolicy(for: baseSchemaPolicy) ?? baseSchemaPolicy
    let preparedSchemas = try PreparedTurnSchemas(
      schema: bridged.schema,
      tools: bridged.options.effectiveTools,
      outputEncoding: schemaPolicy.outputEncoding,
      toolEncoding: schemaPolicy.toolEncoding,
      wrapsNonObjectRoots: schemaPolicy.wrapsNonObjectRoots,
    )

    let buildContext = OpenAIRequestBuildContext(
      origin: resolvedEndpoint.canonicalOrigin,
      bridged: bridged,
      preparedSchemas: preparedSchemas,
      schemaPolicy: schemaPolicy,
    )
    var builtRequest = try dialect.buildRequest(context: buildContext)
    if let wireExtension = configuration.wireExtension {
      try wireExtension.base.prepareRequest(&builtRequest.body)
    }
    let validationSchemas = preparedSchemas.restrictingValidation(to: builtRequest.allowedFunctionNames)
    let endpoint = configuration.endpoint
    let headers = try await endpoint.prepareHeaders(
      for: .inference, defaultHeaders: configuration.defaultInferenceHeaders,
    )
    let httpClient = RemoteHTTPClient(
      transport: endpoint.transport,
      retryPolicy: configuration.execution.retryPolicy,
      errorFamily: .openAI,
    )
    let sink = GenerationChannelSink(channel: channel)

    let httpRequest = headers.makeRequest(
      method: "POST", url: resolvedEndpoint.url, body: builtRequest.body.encodedData(),
      timeout: configuration.execution.requestTimeout,
    )
    let roundPrefix =
      "\(request.id.uuidString)_\(dialect.roundPrefixTag)\(request.transcript.count)_\(UUID().uuidString.prefix(8))"

    do {
      try await httpClient.stream(
        httpRequest,
        mode: .sseWithJSONFallback,
        sseIdleTimeout: configuration.execution.sseIdleTimeout,
      ) { delivery, attempt in
        sink.bind(to: attempt)
        if builtRequest.commitsOnServerAcceptance {
          attempt.markCommitted()
        }
        try await consumeDelivery(
          delivery,
          attempt: attempt,
          roundPrefix: roundPrefix,
          resolvedEndpoint: resolvedEndpoint,
          schemaPolicy: schemaPolicy,
          preparedSchemas: validationSchemas,
          sink: sink,
        )
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch let failure as RemoteHTTPFailure {
      throw failure.toFoundationModelsError()
    }
  }

  // MARK: - Delivery Consumption

  private struct DeliveryEmissionState {
    let roundPrefix: String
    let hasStructuredOutput: Bool
    let isJSONObjectOutput: Bool
    var envelope: OpenAIOutputEnvelope?
    var streamedJSON = ""
    var streamedReasoningKeys: Set<String> = []
    let sink: GenerationChannelSink

    var structuredSegmentID: String? { hasStructuredOutput ? roundPrefix : nil }
  }

  private nonisolated(nonsending) func consumeDelivery(
    _ delivery: RemoteHTTPDelivery,
    attempt: RemoteHTTPAttempt,
    roundPrefix: String,
    resolvedEndpoint: ResolvedInferenceEndpoint,
    schemaPolicy: OpenAISchemaPolicy,
    preparedSchemas: PreparedTurnSchemas,
    sink: GenerationChannelSink,
  ) async throws {
    let hasStructuredOutput = preparedSchemas.output != nil
    let isJSONObjectOutput = hasStructuredOutput && schemaPolicy.outputEncoding == .jsonObject
    var decoder = dialect.makeTurnDecoder(output: preparedSchemas.output)
    let isStreaming = delivery.isSSE
    var emission = DeliveryEmissionState(
      roundPrefix: roundPrefix, hasStructuredOutput: hasStructuredOutput,
      isJSONObjectOutput: isJSONObjectOutput,
      envelope: preparedSchemas.output?.usesEnvelope == true ? OpenAIOutputEnvelope() : nil, sink: sink,
    )

    switch delivery {
    case .sse(let eventStream):
      for try await event in eventStream {
        try Task.checkCancellation()
        let deltas = try decoder.ingestSSEEvent(event, attempt: attempt)
        try await dispatchDeltas(deltas, state: &emission)
        if decoder.isTerminal { break }
      }
      // Mandatory post-loop cancellation check before emitting trailing/final events.
      try Task.checkCancellation()

      // Only flush buffered extension deltas after a clean terminal boundary so premature EOF
      // or content-filtered/incomplete streams never emit provisional text before finalization.
      if decoder.isCompletedForFlush {
        try await dispatchDeltas(decoder.finishSSE(), state: &emission)
      }

    case .buffered(let response):
      let root: JSONObject
      do {
        root = try JSONObject.parse(response.body)
      } catch {
        throw RemoteModelError.incompatibleEndpoint(
          statusCode: response.statusCode,
          message: "Expected JSON object in OpenAI response: \(error.localizedDescription)",
        )
      }

      let deltas = try decoder.ingestUnaryJSON(root, attempt: attempt)
      try await dispatchDeltas(deltas, state: &emission)
    }

    let turn = decoder.finalize(
      isStreaming: isStreaming,
      resolvedEndpoint: resolvedEndpoint,
      protocolID: dialect.protocolID,
      roundPrefix: roundPrefix,
      didEmitResponseText: sink.didEmitResponseText,
      wireExtension: configuration.wireExtension,
    )
    try await finalizeTurn(
      turn,
      isStreaming: isStreaming,
      preparedSchemas: preparedSchemas,
      emission: emission,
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
        state.streamedReasoningKeys.insert(entryKey)
        try await state.sink.appendReasoningText(text, entryID: "\(state.roundPrefix)_\(entryKey)")

      case .text(let entryKey, let text):
        guard !state.isJSONObjectOutput, !text.isEmpty else { continue }
        let visible = state.envelope?.consume(text) ?? text
        guard !visible.isEmpty else { continue }
        if state.hasStructuredOutput { state.streamedJSON.append(visible) }
        try await state.sink.appendResponseText(
          visible, entryID: "\(state.roundPrefix)_\(entryKey)", segmentID: state.structuredSegmentID,
        )

      case .dataEntry(let entryKey, let entry):
        try await state.sink.updateDataEntry(entry, entryID: "\(state.roundPrefix)_\(entryKey)")
      }
    }
  }

  // MARK: - Unified Turn Finalization

  private nonisolated(nonsending) func finalizeTurn(
    _ turn: OpenAINormalizedTurn,
    isStreaming: Bool,
    preparedSchemas: PreparedTurnSchemas,
    emission: DeliveryEmissionState,
  ) async throws {
    try Task.checkCancellation()
    let sink = emission.sink
    let roundPrefix = emission.roundPrefix

    // 1. Premature EOF guard for streaming responses.
    if isStreaming, let prematureEOF = turn.prematureEOFMessage {
      throw RemoteModelError.responseInterrupted(message: prematureEOF)
    }

    // 2. Report token usage and extension response metadata before validation so observers
    //    see usage and routing metadata even if schema or tool validation fails.
    sink.notifyUsageObserver(turn.usage, observer: configuration.tokenUsageObserver)
    try sink.checkCancellation()
    if let metadata = turn.extensionResponseMetadata {
      configuration.responseMetadataObserver?(metadata)
      try sink.checkCancellation()
    }

    // A blocked or incomplete response must never authorize a tool invocation.
    let rawText = turn.messages.map(\.text).joined(separator: "\n")
    let answer = emission.envelope == nil ? rawText : OpenAIOutputEnvelope.completeValue(in: rawText)
    let hasAnswer = answer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    let hasFinalMedia = turn.dataEntries.contains(where: \.isFinalMedia)
    if turn.isContentFiltered {
      throw LanguageModelError.guardrailViolation(
        .init(debugDescription: "Response blocked by content_filter.")
      )
    }
    if let reason = turn.interruptedReason {
      throw RemoteModelError.responseInterrupted(
        message: "Response generation was interrupted (reason: \(reason))."
      )
    }
    if let detail = turn.mediaCorruptionDetail {
      throw RemoteModelError.incompatibleEndpoint(statusCode: sink.responseStatusCode, message: detail)
    }
    if let refusal = turn.refusalText, !refusal.isEmpty, (!hasAnswer && !hasFinalMedia) || !turn.toolCalls.isEmpty {
      throw LanguageModelError.refusal(
        .init(explanation: refusal, debugDescription: "The model refused to respond.")
      )
    }
    if let reason = turn.incompleteReason {
      if preparedSchemas.output != nil {
        throw GeneratedContent.ParsingError(
          rawContent: rawText,
          debugDescription: "Structured output was incomplete.",
        )
      }
      if !turn.toolCalls.isEmpty || turn.hasUnfinishedMedia
        || (!hasAnswer && !sink.didEmitResponseText && !hasFinalMedia)
      {
        throw RemoteModelError.responseInterrupted(message: "Response output was incomplete (reason: \(reason)).")
      }
    } else if turn.hasUnfinishedMedia {
      throw RemoteModelError.responseInterrupted(message: "Response image generation did not complete.")
    }

    // 3. Validate all assembled tool calls (wire integrity, JSON object syntax, and `@Guide` constraints).
    if !turn.toolCalls.isEmpty {
      for call in turn.toolCalls {
        guard !call.callID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !call.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          call.corruptionDetail == nil
        else {
          let detail = call.corruptionDetail.map { " (\($0))" } ?? ""
          throw RemoteModelError.incompatibleEndpoint(
            statusCode: sink.responseStatusCode,
            message: "Invalid tool call wire frame\(detail).",
          )
        }
        do {
          _ = try JSONObject.parse(call.arguments)
        } catch {
          throw GeneratedContent.ParsingError(
            rawContent: call.arguments,
            underlyingError: error,
            debugDescription: "Malformed JSON object in tool call arguments.",
          )
        }
        guard (try? GeneratedContent(json: call.arguments)) != nil else {
          throw GeneratedContent.ParsingError(
            rawContent: call.arguments,
            debugDescription: "Malformed JSON object in tool call arguments.",
          )
        }
        try preparedSchemas.validateToolArguments(call.arguments, forToolNamed: call.name)
      }
    }

    // 4. Backfill unstreamed reasoning text, signatures, and metadata.
    var emittedReasoningKeys = emission.streamedReasoningKeys
    for item in turn.reasoningItems {
      let entryID = "\(roundPrefix)_\(item.entryKey)"
      if !emittedReasoningKeys.contains(item.entryKey) && !item.visibleText.isEmpty {
        emittedReasoningKeys.insert(item.entryKey)
        try await sink.appendReasoningText(item.visibleText, entryID: entryID)
      }
      if let signature = item.signature, !signature.isEmpty {
        try await sink.updateReasoningSignature(signature, entryID: entryID)
      }
      if !item.metadata.isEmpty {
        try await sink.updateReasoningMetadata(Self.erasedMetadata(item.metadata), entryID: entryID)
      }
    }

    // 5. Tool-only rounds need no answer. A malformed envelope may have emitted no fragments at all.
    let streamed = sink.didEmitResponseText
    var finalText = rawText
    let expectsAnswer = turn.toolCalls.isEmpty || (emission.envelope != nil && !rawText.allSatisfy(\.isWhitespace))
    if expectsAnswer {
      guard let answer else {
        throw GeneratedContent.ParsingError(
          rawContent: rawText, debugDescription: "Expected a JSON object with exactly one 'value' field.",
        )
      }
      finalText = try preparedSchemas.output?.validateOutput(answer) ?? answer
    }
    let tokenCount = max(1, turn.usage.outputTokens)
    if !streamed, expectsAnswer, let last = turn.messages.last, !finalText.isEmpty {
      try await sink.appendResponseText(
        finalText, entryID: "\(roundPrefix)_\(last.entryKey)", tokenCount: tokenCount,
      )
    } else if streamed, let segmentID = emission.structuredSegmentID, finalText != emission.streamedJSON,
      let entryID = sink.lastResponseEntryID
    {
      // A late snapshot can extend an earlier fragment after a later one has already streamed.
      try await sink.replaceResponseText(finalText, entryID: entryID, segmentID: segmentID, tokenCount: tokenCount)
    }

    // 6. Emit final top-level data entries (overwriting any progressive previews by entryKey).
    for item in turn.dataEntries {
      try await sink.updateDataEntry(
        item.entry, entryID: "\(roundPrefix)_\(item.entryKey)", isFinalMedia: item.isFinalMedia,
      )
    }

    // 6b. Pure-media free-text turns require an empty response entry so FoundationModels succeeds and records usage.
    if preparedSchemas.output == nil, turn.toolCalls.isEmpty, !sink.didEmitResponseText, hasFinalMedia {
      try await sink.emitEmptyResponseText(entryID: "\(roundPrefix)_response")
    }

    // 7. A late delta can update an earlier entry. Bind each snapshot to its own channel key.
    if sink.didEmitResponseText {
      let messages = streamed ? turn.messages[...] : turn.messages.suffix(1)
      for message in messages where !message.metadata.isEmpty {
        try await sink.updateResponseMetadata(
          Self.erasedMetadata(message.metadata), entryID: "\(roundPrefix)_\(message.entryKey)",
        )
      }
    }

    // 8. Emit the validated tool round and attach usage once.
    if !turn.toolCalls.isEmpty {
      let toolCallsEntryID = "\(roundPrefix)_tool_calls"
      for call in turn.toolCalls {
        try await sink.emitToolCall(
          entryID: toolCallsEntryID,
          callID: call.callID,
          name: call.name,
          arguments: call.arguments,
          metadata: Self.erasedMetadata(call.metadata),
        )
      }
    }
    try await sink.attachUsage(turn.usage, preferToolCalls: !turn.toolCalls.isEmpty)
  }

  private static func erasedMetadata(
    _ metadata: [String: any ConvertibleToGeneratedContent & Sendable]
  ) -> [String: any ConvertibleToGeneratedContent] {
    metadata.mapValues { $0 }
  }
}
