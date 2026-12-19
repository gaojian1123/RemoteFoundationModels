import Foundation
import FoundationModels

/// Immutable per-turn context passed into `OpenAIProtocolDialect.buildRequest(context:)`.
struct OpenAIRequestBuildContext: Sendable {
  var endpointURL: URL
  var origin: String
  var authHeaders: ResolvedAuthenticationHeaders
  var extraHeaders: [String: String]
  var bridged: BridgedGenerationRequest
  var preparedSchemas: PreparedTurnSchemas

  func makeRequest(body: JSONObject, timeout: Duration) throws -> HTTPRequest {
    let headers = try authHeaders.mergedRequestHeaders(
      defaults: [("Accept", "text/event-stream")],
      extraHeaders: extraHeaders,
      requiredHeaders: [("Content-Type", "application/json")],
    )
    return HTTPRequest(
      method: "POST",
      url: endpointURL,
      headers: headers,
      body: body.encodedData(),
      timeout: timeout,
      sensitiveHeaderNames: authHeaders.sensitiveHeaderNames,
    )
  }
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

struct OpenAINormalizedMessage: Sendable {
  var entryKey: String
  var text: String
  var metadata: [String: any ConvertibleToGeneratedContent & Sendable] = [:]
}

/// Protocol-normalized turn snapshot produced by `OpenAITurnDecoder.finalize(isStreaming:origin:)`.
struct OpenAINormalizedTurn: Sendable {
  var prematureEOFMessage: String?
  var usage: RemoteTokenUsage
  var reasoningItems: [OpenAINormalizedReasoningItem]
  var toolCalls: [OpenAINormalizedToolCall]
  var messages: [OpenAINormalizedMessage]
  var refusalText: String?
  var isContentFiltered: Bool
  var incompleteReason: String?
}

/// Stateful per-attempt wire decoder turning SSE events or unary JSON into `OpenAITurnDelta`s
/// and a final `OpenAINormalizedTurn`.
protocol OpenAITurnDecoder: Sendable {
  var isTerminal: Bool { get }
  mutating func ingestSSEEvent(_ event: SSEEvent, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta]
  mutating func finishSSE() -> [OpenAITurnDelta]
  mutating func ingestUnaryJSON(_ root: JSONObject, attempt: RemoteHTTPAttempt) throws -> [OpenAITurnDelta]
  func finalize(isStreaming: Bool, origin: String) -> OpenAINormalizedTurn
}

/// Minimal 2-operation protocol seam separating OpenAI Chat Completions and Responses dialects
/// from the shared turn execution driver.
protocol OpenAIProtocolDialect: Sendable {
  associatedtype Decoder: OpenAITurnDecoder

  var endpointTarget: InferenceEndpointTarget { get }
  var roundPrefixTag: String { get }

  func buildRequest(context: OpenAIRequestBuildContext) throws -> HTTPRequest
  func makeTurnDecoder(request: LanguageModelExecutorGenerationRequest) -> Decoder
}

/// Configuration bundle driving a single `OpenAITurnDriver` execution.
struct OpenAITurnDriverConfiguration: Sendable {
  var baseURL: URL?
  var modelID: String
  var endpoint: RemoteEndpoint
  var capabilities: LanguageModelCapabilities
  var imageEncoding: ImageEncoding
  var pdfAttachments: PDFAttachmentOptions?
  var replaysPriorTurnReasoning: Bool
  var sseIdleTimeout: Duration?
  var retryPolicy: RetryPolicy
  var schemaEncoding: OpenAISchemaEncoding
  var tokenUsageObserver: TokenUsageObserver?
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

    // 1. Validate and resolve inference endpoint + unified resolved-endpoint canonical origin once.
    let resolvedEndpoint = try EndpointURLResolver.resolveInference(
      baseURL: configuration.baseURL,
      endpoint: configuration.endpoint,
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

    // 3. Prepare output and tool JSON Schemas once per turn.
    let preparedSchemas = try PreparedTurnSchemas(
      schema: bridged.schema,
      tools: bridged.options.effectiveTools,
    )

    let endpoint = configuration.endpoint
    let authHeaders = try await endpoint.authentication.resolvedHeaders(style: .bearer)
    let httpClient = RemoteHTTPClient(
      transport: endpoint.transport,
      retryPolicy: configuration.retryPolicy,
    )
    let sink = GenerationChannelSink(channel: channel)

    let buildContext = OpenAIRequestBuildContext(
      endpointURL: resolvedEndpoint.url,
      origin: resolvedEndpoint.canonicalOrigin,
      authHeaders: authHeaders,
      extraHeaders: endpoint.extraHeaders,
      bridged: bridged,
      preparedSchemas: preparedSchemas,
    )
    let httpRequest = try dialect.buildRequest(context: buildContext)
    let roundPrefix =
      "\(request.id.uuidString)_\(dialect.roundPrefixTag)\(request.transcript.count)_\(UUID().uuidString.prefix(8))"

    do {
      try await httpClient.stream(
        httpRequest,
        mode: .sseWithJSONFallback,
        sseIdleTimeout: configuration.sseIdleTimeout,
      ) { delivery, attempt in
        sink.bind(to: attempt)
        try await consumeDelivery(
          delivery,
          attempt: attempt,
          roundPrefix: roundPrefix,
          origin: resolvedEndpoint.canonicalOrigin,
          request: request,
          preparedSchemas: preparedSchemas,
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
    let suppressDirectTextStream: Bool
    var streamedReasoningKeys: Set<String> = []
    let sink: GenerationChannelSink
  }

  private nonisolated(nonsending) func consumeDelivery(
    _ delivery: RemoteHTTPDelivery,
    attempt: RemoteHTTPAttempt,
    roundPrefix: String,
    origin: String,
    request: LanguageModelExecutorGenerationRequest,
    preparedSchemas: PreparedTurnSchemas,
    sink: GenerationChannelSink,
  ) async throws {
    var decoder = dialect.makeTurnDecoder(request: request)
    let isStreaming = delivery.isSSE
    var emission = DeliveryEmissionState(
      roundPrefix: roundPrefix,
      suppressDirectTextStream: preparedSchemas.output != nil && configuration.schemaEncoding == .jsonObject,
      sink: sink,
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

      let deltas = try decoder.ingestUnaryJSON(root, attempt: attempt)
      try await dispatchDeltas(deltas, state: &emission)
    }

    var turn = decoder.finalize(isStreaming: isStreaming, origin: origin)
    turn.refusalText = turn.refusalText.map(attempt.redact)
    turn.incompleteReason = turn.incompleteReason.map(attempt.redact)
    try await finalizeTurn(
      turn,
      isStreaming: isStreaming,
      roundPrefix: roundPrefix,
      preparedSchemas: preparedSchemas,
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
        state.streamedReasoningKeys.insert(entryKey)
        try await state.sink.appendReasoningText(text, entryID: "\(state.roundPrefix)_\(entryKey)")

      case .text(let entryKey, let text):
        guard !state.suppressDirectTextStream, !text.isEmpty else { continue }
        try await state.sink.appendResponseText(text, entryID: "\(state.roundPrefix)_\(entryKey)")
      }
    }
  }

  // MARK: - Unified Turn Finalization

  private nonisolated(nonsending) func finalizeTurn(
    _ turn: OpenAINormalizedTurn,
    isStreaming: Bool,
    roundPrefix: String,
    preparedSchemas: PreparedTurnSchemas,
    streamedReasoningKeys: Set<String>,
    sink: GenerationChannelSink,
  ) async throws {
    try Task.checkCancellation()

    // 1. Premature EOF guard for streaming responses.
    if isStreaming, let prematureEOF = turn.prematureEOFMessage {
      throw RemoteModelError.streamInterrupted(message: prematureEOF)
    }

    // 2. Report token usage before validation so observers see usage even if schema validation fails.
    sink.notifyUsageObserver(turn.usage, observer: configuration.tokenUsageObserver)
    try sink.checkCancellation()

    // A blocked or incomplete response must never authorize a tool invocation.
    let rawText = turn.messages.map(\.text).joined(separator: "\n")
    let trimmedText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    if turn.isContentFiltered {
      throw LanguageModelError.guardrailViolation(
        .init(debugDescription: "Response blocked by content_filter.")
      )
    }
    if let refusal = turn.refusalText, !refusal.isEmpty, trimmedText.isEmpty || !turn.toolCalls.isEmpty {
      throw LanguageModelError.refusal(
        .init(
          explanation: refusal,
          debugDescription: "Model refused to respond: \(refusal)",
        )
      )
    }
    if let incompleteReason = turn.incompleteReason {
      if preparedSchemas.output != nil {
        throw GeneratedContent.ParsingError(
          rawContent: rawText,
          debugDescription: "Structured output was incomplete (reason: \(incompleteReason)).",
        )
      }
      if !turn.toolCalls.isEmpty || (trimmedText.isEmpty && !sink.didEmitResponseText) {
        throw RemoteModelError.streamInterrupted(message: "Response output incomplete (reason: \(incompleteReason)).")
      }
    }

    // 3. Validate all assembled tool calls (syntax + client-side `@Guide` constraints) before emitting events.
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
          throw RemoteModelError.incompatibleEndpoint(statusCode: 200, message: reason)
        }
        try preparedSchemas.validateToolArguments(call.arguments, forToolNamed: call.name)
      }
    }

    // 4. Backfill unstreamed reasoning text, signatures, and metadata.
    var emittedReasoningKeys = streamedReasoningKeys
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

    // 5. Validate the final answer, not intermediate messages preceding tool calls.
    let streamed = sink.didEmitResponseText
    if turn.toolCalls.isEmpty {
      let finalText =
        try preparedSchemas.output?.validateOutput(rawText, for: configuration.schemaEncoding.preparedEncoding)
        ?? rawText
      let tokenCount = max(1, turn.usage.outputTokens)
      if !streamed, let last = turn.messages.last {
        try await sink.appendResponseText(
          finalText, entryID: "\(roundPrefix)_\(last.entryKey)", tokenCount: tokenCount,
        )
      } else if finalText != rawText, turn.messages.count == 1, let entryID = sink.lastResponseEntryID {
        try await sink.replaceResponseText(finalText, entryID: entryID, tokenCount: tokenCount)
      }
    }

    // 6. A late delta can update an earlier entry. Bind each snapshot to its own channel key.
    if sink.didEmitResponseText {
      let messages = streamed ? turn.messages[...] : turn.messages.suffix(1)
      for message in messages where !message.metadata.isEmpty {
        var metadata = message.metadata
        if !streamed && turn.messages.count > 1 {
          // JSON mode emitted one combined answer, not the last wire fragment.
          metadata.removeValue(forKey: OpenAIReplayMetadata.itemJSON)
        }
        try await sink.updateResponseMetadata(
          Self.erasedMetadata(metadata), entryID: "\(roundPrefix)_\(message.entryKey)",
        )
      }
    }

    // 7. Emit the validated tool round and attach usage once.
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
