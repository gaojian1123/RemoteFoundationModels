import Foundation
import FoundationModels

/// Stateful per-turn translator converting Gemini Interactions `steps` SSE streams
/// (or unary `application/json` responses) into `LanguageModelExecutorGenerationChannel` events.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
final class GeminiStreamTranslator {
  enum HopOutcome: Sendable, Equatable {
    case completed(status: String)
    case requiresContinuation(token: String?)
  }

  private enum StepKind {
    case thought(
      entryID: String,
      globalIndex: Int,
      rawStep: JSONObject,
      summaryText: String,
      signature: String?,
      emittedSignature: Bool,
    )
    case modelOutput(
      entryID: String,
      globalIndex: Int,
      rawStep: JSONObject,
      text: String,
      suppressIncrementalStreaming: Bool,
    )
    case functionCall(
      globalIndex: Int,
      rawStep: JSONObject,
      callID: String,
      name: String,
      initialArgumentsObject: JSONObject?,
      initialArgumentsString: String?,
      argumentsBuffer: String,
    )
    case unknown
  }

  private let turnID: String
  private let canonicalOrigin: String
  private let isStructuredOutput: Bool
  private let toolSchemasByName: [String: PreparedGenerationSchema]
  private let sink: GenerationChannelSink

  private let structuredResponseEntryID: String
  private let structuredSegmentID: String
  private let freeTextResponseEntryID: String
  private let toolCallsEntryID: String

  private var nextGlobalStepIndex = 0
  private var activeSteps: [Int: StepKind] = [:]
  private var recordedResponseSteps: [(at: Int, step: JSONObject)] = []

  private var lastSubstantiveStructuredText: String?
  private var latestStructuredText: String?

  private var accumulatedUsage = GeminiInteractionsUsage()
  private var hasUsage = false

  init(
    turnID: String = UUID().uuidString,
    canonicalOrigin: String,
    isStructuredOutput: Bool,
    toolSchemasByName: [String: PreparedGenerationSchema] = [:],
    sink: GenerationChannelSink,
  ) {
    self.turnID = turnID
    self.canonicalOrigin = canonicalOrigin
    self.isStructuredOutput = isStructuredOutput
    self.toolSchemasByName = toolSchemasByName
    self.sink = sink
    self.structuredResponseEntryID = "\(turnID)_response_structured"
    self.structuredSegmentID = "\(turnID)_structured_seg"
    self.freeTextResponseEntryID = "\(turnID)_response"
    self.toolCallsEntryID = "\(turnID)_tool_calls"
  }

  var hasCommittedOutput: Bool {
    sink.hasCommittedOutput
  }

  var finalStructuredText: String? {
    lastSubstantiveStructuredText ?? latestStructuredText
  }

  var didEmitToolCalls: Bool {
    sink.didEmitToolCalls
  }

  private var accumulatedRemoteTokenUsage: RemoteTokenUsage? {
    guard hasUsage else { return nil }
    return RemoteTokenUsage(
      inputTokens: accumulatedUsage.totalInputTokens,
      outputTokens: accumulatedUsage.totalOutputTokens + accumulatedUsage.totalThoughtTokens,
      cachedInputTokens: accumulatedUsage.totalCachedTokens,
      reasoningTokens: accumulatedUsage.totalThoughtTokens,
    )
  }

  // MARK: - Delivery Processing

  func process(
    _ delivery: RemoteHTTPDelivery,
    attempt: RemoteHTTPAttempt,
  ) async throws -> HopOutcome {
    activeSteps.removeAll(keepingCapacity: true)
    return try await sink.withCommitObserver({ attempt.markCommitted() }) {
      switch delivery {
      case .sse(let events):
        return try await processSSEEvents(events, attempt: attempt)
      case .buffered(let response):
        return try await processUnaryJSON(response.body, attempt: attempt)
      }
    }
  }

  private func processSSEEvents(
    _ events: AsyncThrowingStream<SSEEvent, any Error>,
    attempt: RemoteHTTPAttempt,
  ) async throws -> HopOutcome {
    var terminalOutcome: HopOutcome?

    for try await sseEvent in events {
      try Task.checkCancellation()
      if let outcome = try await handleSSEEvent(sseEvent, attempt: attempt) {
        terminalOutcome = outcome
      }
    }

    try Task.checkCancellation()

    guard let terminalOutcome else {
      throw RemoteModelError.streamInterrupted(
        message: "Gemini Interactions stream ended before receiving an interaction.completed event."
      )
    }
    return terminalOutcome
  }

  private func processUnaryJSON(
    _ data: Data,
    attempt: RemoteHTTPAttempt,
  ) async throws -> HopOutcome {
    let parsed: JSONValue
    do {
      parsed = try JSONValue.parse(data)
    } catch {
      throw RemoteModelError.streamInterrupted(
        message: "Failed to parse unary Gemini Interactions JSON response: \(error.localizedDescription)"
      )
    }

    let root: JSONObject
    switch parsed {
    case .object(let obj):
      root = obj
    case .array(let items):
      if let firstObj = items.first?.objectValue, RemoteHTTPClient.hasExplicitEmbeddedError(in: firstObj) {
        throw attempt.decodeEmbeddedError(from: firstObj)
      }
      throw RemoteModelError.streamInterrupted(
        message: "Failed to parse unary Gemini Interactions JSON response: expected JSON object."
      )
    default:
      throw RemoteModelError.streamInterrupted(
        message: "Failed to parse unary Gemini Interactions JSON response: expected JSON object."
      )
    }

    let interaction = root["interaction"]?.objectValue ?? root
    let rawStatus = (interaction["status"]?.stringValue ?? root["status"]?.stringValue ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if rawStatus == "cancelled" || rawStatus == "canceled" {
      throw CancellationError()
    }
    if RemoteHTTPClient.hasExplicitEmbeddedError(in: root) {
      throw attempt.decodeEmbeddedError(from: root)
    }
    if rawStatus == "failed" || rawStatus == "error" {
      let errorPayload = extractFailurePayload(from: interaction, outerRoot: root)
      throw attempt.decodeEmbeddedError(from: errorPayload)
    }

    if root["interaction"] == nil && root["steps"] == nil && root["status"] == nil
      && RemoteHTTPClient.hasFlatErrorEnvelope(in: root)
    {
      throw attempt.decodeEmbeddedError(from: root)
    }
    if interaction["steps"] == nil && interaction["status"] == nil
      && RemoteHTTPClient.hasFlatErrorEnvelope(in: interaction)
    {
      throw attempt.decodeEmbeddedError(from: interaction)
    }

    if let steps = interaction["steps"]?.arrayValue {
      for (index, stepValue) in steps.enumerated() {
        guard let stepObj = stepValue.objectValue else { continue }
        await handleStepStart(index: index, step: stepObj)
        try await handleStepStop(index: index)
      }
    }
    return try await handleInteractionCompleted(interaction, attempt: attempt)
  }

  // MARK: - Usage Finalization

  func emitAccumulatedUsage(finalStatus: String) async {
    guard let usage = accumulatedRemoteTokenUsage else { return }
    let isPureToolTurn =
      finalStatus == "requires_action"
      || (!sink.didEmitResponseText && sink.didEmitToolCalls)
    await sink.attachUsage(usage, preferToolCalls: isPureToolTurn)
  }

  func notifyUsageObserver(_ observer: TokenUsageObserver?) {
    guard let usage = accumulatedRemoteTokenUsage else { return }
    sink.notifyUsageObserver(usage, observer: observer)
  }

  // MARK: - Wire Event Dispatch

  private func handleSSEEvent(
    _ sseEvent: SSEEvent,
    attempt: RemoteHTTPAttempt,
  ) async throws -> HopOutcome? {
    let wireEvent: GeminiInteractionsWireEvent
    do {
      wireEvent = try GeminiInteractionsWireEvent.parse(from: sseEvent)
    } catch {
      throw RemoteModelError.streamInterrupted(
        message: "Failed to parse Gemini Interactions SSE event: \(error.localizedDescription)"
      )
    }

    switch wireEvent {
    case .interactionCreated, .interactionStatusUpdate, .done, .unknown:
      return nil

    case .stepStart(let index, let step):
      await handleStepStart(index: index, step: step)
      return nil

    case .stepDelta(let index, let delta):
      await handleStepDelta(index: index, delta: delta)
      return nil

    case .stepStop(let index):
      try await handleStepStop(index: index)
      return nil

    case .interactionCompleted(let interaction):
      return try await handleInteractionCompleted(interaction, attempt: attempt)

    case .error(let payload):
      throw attempt.decodeEmbeddedError(from: payload)
    }
  }

  private func handleStepStart(index: Int, step: JSONObject) async {
    let globalIndex = nextGlobalStepIndex
    nextGlobalStepIndex += 1
    let stepType = step["type"]?.stringValue?.lowercased() ?? ""

    switch stepType {
    case "thought":
      let entryID = "\(turnID)_reasoning_\(globalIndex)"
      let seededSummary = Self.extractBlocksText(from: step["summary"])
      let seededSignature = step["signature"]?.stringValue
      var emittedSignature = false

      if !seededSummary.isEmpty {
        await sink.appendReasoningText(seededSummary, entryID: entryID)
      }
      if let seededSignature, !seededSignature.isEmpty {
        await sink.updateReasoningSignature(Data(seededSignature.utf8), entryID: entryID)
        emittedSignature = true
      }

      activeSteps[index] = .thought(
        entryID: entryID,
        globalIndex: globalIndex,
        rawStep: step,
        summaryText: seededSummary,
        signature: seededSignature,
        emittedSignature: emittedSignature,
      )

    case "model_output":
      let entryID = isStructuredOutput ? structuredResponseEntryID : freeTextResponseEntryID
      let seededText =
        Self.extractBlocksText(from: step["content"])
        + (step["text"]?.stringValue ?? "")
      let suppressIncremental = isStructuredOutput && lastSubstantiveStructuredText != nil

      if !seededText.isEmpty {
        if isStructuredOutput {
          if !suppressIncremental {
            await sink.replaceResponseText(
              seededText,
              entryID: entryID,
              segmentID: structuredSegmentID,
            )
          }
        } else {
          await sink.appendResponseText(seededText, entryID: entryID)
        }
      }

      activeSteps[index] = .modelOutput(
        entryID: entryID,
        globalIndex: globalIndex,
        rawStep: step,
        text: seededText,
        suppressIncrementalStreaming: suppressIncremental,
      )

    case "function_call":
      let rawID = step["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
      let callID = rawID.flatMap { $0.isEmpty ? nil : $0 } ?? "call_\(UUID().uuidString.lowercased())"
      let name = step["name"]?.stringValue ?? ""
      let initialArgsObj = step["arguments"]?.objectValue
      let initialArgsStr = step["arguments"]?.stringValue

      activeSteps[index] = .functionCall(
        globalIndex: globalIndex,
        rawStep: step,
        callID: callID,
        name: name,
        initialArgumentsObject: initialArgsObj,
        initialArgumentsString: initialArgsStr,
        argumentsBuffer: initialArgsObj == nil ? (initialArgsStr ?? "") : "",
      )

    default:
      activeSteps[index] = .unknown
    }
  }

  private func handleStepDelta(index: Int, delta: JSONObject) async {
    let deltaType = delta["type"]?.stringValue?.lowercased() ?? ""

    // Lazily initialize step if server omitted `step.start`.
    if activeSteps[index] == nil {
      switch deltaType {
      case "thought_summary", "thought_signature":
        await handleStepStart(index: index, step: JSONObject([("type", .string("thought"))]))
      case "text":
        await handleStepStart(index: index, step: JSONObject([("type", .string("model_output"))]))
      case "arguments_delta":
        await handleStepStart(index: index, step: JSONObject([("type", .string("function_call"))]))
      default:
        return
      }
    }

    guard let current = activeSteps[index] else { return }

    switch (current, deltaType) {
    case (
      .thought(let entryID, let globalIndex, let rawStep, var summaryText, let signature, let emittedSignature),
      "thought_summary",
    ):
      let chunk =
        delta["content"]?["text"]?.stringValue
        ?? delta["text"]?.stringValue
        ?? ""
      if !chunk.isEmpty {
        summaryText.append(chunk)
        await sink.appendReasoningText(chunk, entryID: entryID)
      }
      activeSteps[index] = .thought(
        entryID: entryID,
        globalIndex: globalIndex,
        rawStep: rawStep,
        summaryText: summaryText,
        signature: signature,
        emittedSignature: emittedSignature,
      )

    case (.thought(let entryID, let globalIndex, let rawStep, let summaryText, _, _), "thought_signature"):
      let sig = delta["signature"]?.stringValue ?? ""
      var didEmit = false
      if !sig.isEmpty {
        await sink.updateReasoningSignature(Data(sig.utf8), entryID: entryID)
        didEmit = true
      }
      activeSteps[index] = .thought(
        entryID: entryID,
        globalIndex: globalIndex,
        rawStep: rawStep,
        summaryText: summaryText,
        signature: sig.isEmpty ? nil : sig,
        emittedSignature: didEmit,
      )

    case (.modelOutput(let entryID, let globalIndex, let rawStep, var text, let suppressIncremental), "text"):
      let chunk = delta["text"]?.stringValue ?? ""
      if !chunk.isEmpty {
        text.append(chunk)
        if isStructuredOutput {
          if !suppressIncremental {
            await sink.replaceResponseText(
              text,
              entryID: entryID,
              segmentID: structuredSegmentID,
            )
          }
        } else {
          await sink.appendResponseText(chunk, entryID: entryID)
        }
      }
      activeSteps[index] = .modelOutput(
        entryID: entryID,
        globalIndex: globalIndex,
        rawStep: rawStep,
        text: text,
        suppressIncrementalStreaming: suppressIncremental,
      )

    case (
      .functionCall(let globalIndex, let rawStep, let callID, var name, let initialObj, let initialStr, var buffer),
      "arguments_delta",
    ):
      if let deltaName = delta["name"]?.stringValue, !deltaName.isEmpty, name.isEmpty {
        name = deltaName
      }
      let chunk =
        delta["arguments"]?.stringValue
        ?? delta["delta"]?.stringValue
        ?? ""
      buffer.append(chunk)
      activeSteps[index] = .functionCall(
        globalIndex: globalIndex,
        rawStep: rawStep,
        callID: callID,
        name: name,
        initialArgumentsObject: initialObj,
        initialArgumentsString: initialStr,
        argumentsBuffer: buffer,
      )

    default:
      // Forward-compatible: unknown delta types are silently ignored.
      break
    }
  }

  private func handleStepStop(index: Int) async throws {
    guard let step = activeSteps.removeValue(forKey: index) else {
      return
    }

    switch step {
    case .thought(let entryID, let globalIndex, let rawStep, let summaryText, let signature, let emittedSignature):
      // Preserve ALL thought steps — including pure-signature thoughts with empty summary!
      let hasSignature = signature.map { !$0.isEmpty } ?? false
      guard hasSignature || !summaryText.isEmpty else {
        return
      }

      if let signature, !signature.isEmpty, !emittedSignature {
        await sink.updateReasoningSignature(Data(signature.utf8), entryID: entryID)
      }

      var verbatim = rawStep
      verbatim["type"] = .string("thought")
      if let signature, !signature.isEmpty {
        verbatim["signature"] = .string(signature)
      }
      if !summaryText.isEmpty {
        verbatim["summary"] = .array([
          .object(
            JSONObject([
              ("type", .string("text")),
              ("text", .string(summaryText)),
            ]))
        ])
      }

      if let metadata = makeStepRecordContent(steps: [(at: globalIndex, step: verbatim)]) {
        await sink.updateReasoningMetadata([GeminiStepMetadata.key: metadata], entryID: entryID)
      }

    case .modelOutput(let entryID, let globalIndex, let rawStep, let text, let suppressIncremental):
      if isStructuredOutput {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSubstantive = !trimmed.isEmpty && trimmed != "{}"

        if suppressIncremental {
          // Only overwrite a previously captured substantive JSON step if this step is also substantive.
          if isSubstantive {
            await sink.replaceResponseText(
              text,
              entryID: entryID,
              segmentID: structuredSegmentID,
            )
            lastSubstantiveStructuredText = text
          }
        } else if let prior = latestStructuredText,
          !prior.isEmpty,
          (try? JSONValue.parse(prior)) == nil,
          (try? JSONValue.parse(prior + text)) != nil
        {
          // Reassemble structured JSON split across continuation hops.
          let combined = prior + text
          await sink.replaceResponseText(
            combined,
            entryID: entryID,
            segmentID: structuredSegmentID,
          )
          lastSubstantiveStructuredText = combined
          latestStructuredText = combined
        } else {
          if isSubstantive, (try? JSONValue.parse(trimmed)) != nil {
            lastSubstantiveStructuredText = text
          }
          latestStructuredText = text
        }
      }

      var verbatim = rawStep
      verbatim["type"] = .string("model_output")
      verbatim["content"] = .array([
        .object(
          JSONObject([
            ("type", .string("text")),
            ("text", .string(text)),
          ]))
      ])
      recordedResponseSteps.append((at: globalIndex, step: verbatim))

      if sink.didEmitResponseText || !text.isEmpty {
        if let metadata = makeStepRecordContent(steps: recordedResponseSteps) {
          await sink.updateResponseMetadata([GeminiStepMetadata.key: metadata], entryID: entryID)
        }
      }

    case .functionCall(let globalIndex, let rawStep, let callID, let name, let initialObj, let initialStr, let buffer):
      let argsObject: JSONObject
      if !buffer.isEmpty {
        do {
          argsObject = try JSONObject.parse(buffer)
        } catch {
          throw GeneratedContent.ParsingError(
            rawContent: buffer,
            underlyingError: error,
            debugDescription: "Malformed JSON object in Gemini function_call arguments for tool '\(name)'.",
          )
        }
      } else if let initialObj {
        argsObject = initialObj
      } else if let initialStr, !initialStr.isEmpty {
        do {
          argsObject = try JSONObject.parse(initialStr)
        } catch {
          throw GeneratedContent.ParsingError(
            rawContent: initialStr,
            underlyingError: error,
            debugDescription: "Malformed JSON object in Gemini function_call arguments for tool '\(name)'.",
          )
        }
      } else {
        argsObject = JSONObject()
      }

      let argsString = argsObject.encodedString()
      if let toolSchema = toolSchemasByName[name] {
        try toolSchema.validateOutput(argsString, for: .strict)
      }
      var verbatim = rawStep
      verbatim["type"] = .string("function_call")
      verbatim["id"] = .string(callID)
      verbatim["name"] = .string(name)
      verbatim["arguments"] = .object(argsObject)

      let metadata: [String: any ConvertibleToGeneratedContent] =
        makeStepRecordContent(steps: [(at: globalIndex, step: verbatim)]).map {
          [GeminiStepMetadata.key: $0]
        } ?? [:]
      await sink.emitToolCall(
        entryID: toolCallsEntryID,
        callID: callID,
        name: name,
        arguments: argsString,
        metadata: metadata,
      )

    case .unknown:
      break
    }
  }

  private func handleInteractionCompleted(
    _ interaction: JSONObject,
    attempt: RemoteHTTPAttempt,
  ) async throws -> HopOutcome {
    let status = (interaction["status"]?.stringValue ?? "completed")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()

    if status == "cancelled" || status == "canceled" {
      throw CancellationError()
    }
    if status == "failed" || status == "error" || RemoteHTTPClient.hasExplicitEmbeddedError(in: interaction) {
      let errorPayload = extractFailurePayload(from: interaction)
      throw attempt.decodeEmbeddedError(from: errorPayload)
    }

    // Flush any open steps in index order if `step.stop` was omitted by the server.
    let openIndices = activeSteps.keys.sorted()
    for index in openIndices {
      try await handleStepStop(index: index)
    }

    switch status {
    case "requires_continuation":
      if let usage = GeminiInteractionsUsage(from: interaction["usage"]?.objectValue) {
        accumulatedUsage.formAccumulate(usage)
        hasUsage = true
      }
      let token = interaction["continuation_token"]?.stringValue
      return .requiresContinuation(token: token)

    case "incomplete":
      if let usage = GeminiInteractionsUsage(from: interaction["usage"]?.objectValue) {
        accumulatedUsage.formAccumulate(usage)
        hasUsage = true
      }
      return .completed(status: status)

    default:
      if let usage = GeminiInteractionsUsage(from: interaction["usage"]?.objectValue) {
        accumulatedUsage.formAccumulate(usage)
        hasUsage = true
      }
      return .completed(status: status)
    }
  }

  // MARK: - Helpers

  private func extractFailurePayload(
    from interaction: JSONObject,
    outerRoot: JSONObject? = nil,
  ) -> JSONObject {
    if let errors = interaction["errors"]?.arrayValue,
      let first = errors.first(where: { RemoteHTTPClient.isNonEmptyErrorValue($0) })
    {
      return JSONObject([("error", first)])
    }
    if let err = interaction["error"], RemoteHTTPClient.isNonEmptyErrorValue(err) {
      return JSONObject([("error", err)])
    }
    if Self.hasFlatFailureDetails(in: interaction) {
      return interaction
    }
    if let outerRoot, Self.hasFlatFailureDetails(in: outerRoot) {
      return outerRoot
    }
    return JSONObject([
      (
        "error",
        .object(
          JSONObject([
            ("code", .string("api_error")),
            ("message", .string("Gemini interaction failed.")),
          ])),
      )
    ])
  }

  private static func hasFlatFailureDetails(in object: JSONObject) -> Bool {
    if let code = object["code"], !code.isNull {
      return true
    }
    if let statusCode = object["status_code"], !statusCode.isNull {
      return true
    }
    if let message = object["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
      !message.isEmpty
    {
      return true
    }
    if let detail = object["detail"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
      !detail.isEmpty
    {
      return true
    }
    return false
  }

  private func makeStepRecordContent(steps: [(at: Int, step: JSONObject)]) -> GeneratedContent? {
    let encodedSteps: [JSONValue] = steps.map { item in
      .object(
        JSONObject([
          ("at", .integer(Int64(item.at))),
          ("step", .object(item.step)),
        ]))
    }
    let payload = JSONObject([
      ("origin", .string(canonicalOrigin)),
      ("turn", .string(turnID)),
      ("steps", .array(encodedSteps)),
    ])
    return try? GeneratedContent(json: payload.encodedString())
  }

  private static func extractBlocksText(from value: JSONValue?) -> String {
    guard let value else { return "" }
    switch value {
    case .string(let s):
      return s
    case .array(let items):
      return items.compactMap { item -> String? in
        if let text = item["text"]?.stringValue {
          return text
        }
        return item.stringValue
      }.joined()
    case .object(let obj):
      return obj["text"]?.stringValue ?? ""
    default:
      return ""
    }
  }
}
