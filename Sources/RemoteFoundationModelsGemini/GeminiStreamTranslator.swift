import Foundation
import FoundationModels
import RemoteFoundationModelsCore

/// Stateful per-turn translator converting Gemini Interactions `steps` SSE streams
/// (or unary `application/json` responses) into `LanguageModelExecutorGenerationChannel` events.
final class GeminiStreamTranslator {
  enum HopOutcome: Sendable, Equatable {
    case completed(status: String)
    case requiresContinuation(token: String?)
  }

  private final class PendingThought {
    let entryID: String
    let globalIndex: Int
    var rawStep: JSONObject
    var summaryDeltas: [JSONValue] = []

    init(entryID: String, globalIndex: Int, rawStep: JSONObject) {
      self.entryID = entryID
      self.globalIndex = globalIndex
      self.rawStep = rawStep
    }
  }

  private enum StepKind {
    case thought(PendingThought)
    case modelOutput(GeminiPendingModelOutput)
    case functionCall(
      globalIndex: Int,
      rawStep: JSONObject,
      callID: String,
      name: String,
      initialArgumentsObject: JSONObject?,
      argumentsBuffer: String,
    )
    case hostedToolCall(globalIndex: Int, toolKind: GeminiInteractionsModel.HostedToolKind, rawStep: JSONObject)
    case hostedToolResult(globalIndex: Int, toolKind: GeminiInteractionsModel.HostedToolKind, rawStep: JSONObject)
    case unknown
  }

  private let turnID: String
  private let canonicalOrigin: String
  private let schemas: PreparedTurnSchemas
  private let sink: GenerationChannelSink

  private var isStructuredOutput: Bool {
    schemas.output != nil
  }

  private let structuredResponseEntryID: String
  private let structuredSegmentID: String
  private let freeTextResponseEntryID: String
  private let toolCallsEntryID: String

  private var nextGlobalStepIndex = 0
  private var activeSteps: [Int: StepKind] = [:]
  private var recordedResponseSteps: [(at: Int, step: JSONObject)] = []
  private var accumulatedResponseText = ""
  private var accumulatedAnnotations: [JSONValue] = []
  private var pendingHostedCalls:
    [String: (toolKind: GeminiInteractionsModel.HostedToolKind, at: Int, step: JSONObject)] = [:]
  private var pendingHostedCallOrder: [String] = []
  private var didEmitFinalMedia = false

  private(set) var finalStructuredText: String?
  private var pendingStructuredPrefix = ""
  private var hasCompleteStructuredValue = false

  private var accumulatedUsage = GeminiInteractionsUsage()
  private var hasUsage = false
  private struct PendingToolCall {
    let id: String
    let name: String
    let arguments: String
    let metadata: GeneratedContent?
  }
  private var pendingToolCalls: [PendingToolCall] = []
  // A stopped step can have a partial audio tail before the interaction reports truncation.
  private struct UnfinishedAudio: Error {}

  // A step can fail validation before the interaction reports its billable usage.
  private var stepValidationError: (any Error)?

  init(
    turnID: String = UUID().uuidString,
    canonicalOrigin: String,
    schemas: PreparedTurnSchemas,
    sink: GenerationChannelSink,
  ) {
    self.turnID = turnID
    self.canonicalOrigin = canonicalOrigin
    self.schemas = schemas
    self.sink = sink
    self.structuredResponseEntryID = "\(turnID)_response_structured"
    self.structuredSegmentID = "\(turnID)_structured_seg"
    self.freeTextResponseEntryID = "\(turnID)_response"
    self.toolCallsEntryID = "\(turnID)_tool_calls"
  }

  var hasCommittedOutput: Bool {
    sink.hasCommittedOutput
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
    stepValidationError = nil
    let previousCalls = pendingToolCalls.count
    let previousSteps = recordedResponseSteps.count
    let previousResponseText = accumulatedResponseText
    let previousAnnotations = accumulatedAnnotations
    let previousHostedCalls = pendingHostedCalls
    let previousHostedOrder = pendingHostedCallOrder
    let previousFinalMedia = didEmitFinalMedia
    let firstIndex = nextGlobalStepIndex
    sink.bind(to: attempt)
    do {
      switch delivery {
      case .sse(let events):
        return try await processSSEEvents(events, attempt: attempt)
      case .buffered(let response):
        return try await processUnaryJSON(response, attempt: attempt)
      }
    } catch {
      // Only successful continuation hops may contribute to a retry's transcript.
      pendingToolCalls.removeSubrange(previousCalls...)
      recordedResponseSteps.removeSubrange(previousSteps...)
      accumulatedResponseText = previousResponseText
      accumulatedAnnotations = previousAnnotations
      pendingHostedCalls = previousHostedCalls
      pendingHostedCallOrder = previousHostedOrder
      didEmitFinalMedia = previousFinalMedia
      nextGlobalStepIndex = firstIndex
      throw error
    }
  }

  private func processSSEEvents(
    _ events: AsyncThrowingStream<SSEEvent, any Error>,
    attempt: RemoteHTTPAttempt,
  ) async throws -> HopOutcome {
    for try await sseEvent in events {
      try Task.checkCancellation()
      if let outcome = try await handleSSEEvent(sseEvent, attempt: attempt) {
        // interaction.completed commits this hop. A later disconnect must not replay it.
        return outcome
      }
    }

    try Task.checkCancellation()
    throw RemoteModelError.responseInterrupted(
      message: "Gemini Interactions stream ended before receiving an interaction.completed event."
    )
  }

  private func processUnaryJSON(
    _ response: BufferedHTTPResponse,
    attempt: RemoteHTTPAttempt,
  ) async throws -> HopOutcome {
    let parsed: JSONValue
    do {
      parsed = try JSONValue.parse(response.body)
    } catch {
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: response.statusCode,
        message: "Failed to parse unary Gemini Interactions JSON response: \(error.localizedDescription)",
      )
    }

    let root: JSONObject
    switch parsed {
    case .object(let obj):
      root = obj
    case .array(let items):
      if let firstObj = items.first?.objectValue, WireErrorFamily.gemini.hasExplicitEmbeddedError(in: firstObj) {
        throw attempt.decodeEmbeddedError(from: firstObj)
      }
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: response.statusCode,
        message: "Failed to parse unary Gemini Interactions JSON response: expected JSON object.",
      )
    default:
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: response.statusCode,
        message: "Failed to parse unary Gemini Interactions JSON response: expected JSON object.",
      )
    }

    return try await handleInteractionCompleted(root, isUnary: true, attempt: attempt)
  }

  // MARK: - Turn Finalization

  func finish(finalStatus: String) async throws {
    if finalStatus == "incomplete", sink.didEmitResponseText {
      pendingToolCalls.removeAll()
    }
    // Flush any hosted tool calls that didn't emit a paired result step.
    for key in pendingHostedCallOrder {
      guard let call = pendingHostedCalls.removeValue(forKey: key) else { continue }
      let entryID = "\(turnID)_hosted_\(call.at)"
      if let entry = GeminiDataEntryBuilder.makeHostedToolOutput(
        entryID: entryID,
        toolKind: call.toolKind,
        callStep: (at: call.at, step: call.step),
        resultStep: nil,
        canonicalOrigin: canonicalOrigin,
        turnID: turnID,
      )?.entry {
        try await sink.updateDataEntry(entry, entryID: entryID)
      }
    }
    pendingHostedCallOrder.removeAll()

    if !accumulatedAnnotations.isEmpty {
      let responseID =
        sink.lastResponseEntryID ?? (isStructuredOutput ? structuredResponseEntryID : freeTextResponseEntryID)
      if let citations = GeminiDataEntryBuilder.makeCitations(
        from: accumulatedAnnotations,
        responseText: accumulatedResponseText,
        responseEntryID: responseID,
      ) {
        try await sink.updateDataEntry(citations, entryID: citations.id)
      }
    }

    if !pendingToolCalls.isEmpty {
      guard finalStatus == "requires_action" || finalStatus == "completed" else {
        throw RemoteModelError.responseInterrupted(
          message: "Gemini interaction ended before completing its tool calls.")
      }
      for call in pendingToolCalls {
        try await sink.emitToolCall(
          entryID: toolCallsEntryID, callID: call.id, name: call.name, arguments: call.arguments,
          metadata: call.metadata.map { [GeminiStepMetadata.key: $0] } ?? [:],
        )
      }
    }

    // Pure-media free-text turns require an empty response entry so FoundationModels succeeds and records usage.
    if !isStructuredOutput, pendingToolCalls.isEmpty, !sink.didEmitResponseText, didEmitFinalMedia {
      try await sink.emitEmptyResponseText(entryID: freeTextResponseEntryID)
    }

    guard let usage = accumulatedRemoteTokenUsage else { return }
    let isPureToolTurn =
      finalStatus == "requires_action"
      || (!sink.didEmitResponseText && sink.didEmitToolCalls)
    try await sink.attachUsage(usage, preferToolCalls: isPureToolTurn)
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
      throw RemoteModelError.responseInterrupted(
        message: "Failed to parse Gemini Interactions SSE event: \(error.localizedDescription)"
      )
    }

    switch wireEvent {
    case .interactionCreated, .interactionStatusUpdate, .done, .unknown:
      return nil

    case .stepStart(let index, let step):
      try await handleStepStart(index: index, step: step)
      return nil

    case .stepDelta(let index, let delta):
      try await handleStepDelta(index: index, delta: delta)
      return nil

    case .stepStop(let index):
      try await handleStepStop(index: index)
      return nil

    case .interactionCompleted(let payload):
      return try await handleInteractionCompleted(payload, isUnary: false, attempt: attempt)

    case .error(let payload):
      throw attempt.decodeEmbeddedError(from: payload)
    }
  }

  private func handleStepStart(index: Int, step: JSONObject) async throws {
    guard stepValidationError == nil else { return }
    let globalIndex = nextGlobalStepIndex
    nextGlobalStepIndex += 1
    let stepType = step["type"]?.stringValue?.lowercased() ?? ""

    switch stepType {
    case "thought":
      let entryID = "\(turnID)_reasoning_\(globalIndex)"
      let seededSummary = Self.extractBlocksText(from: step["summary"])
      if !seededSummary.isEmpty {
        try await sink.appendReasoningText(seededSummary, entryID: entryID)
      }
      if let seededSignature = step["signature"]?.stringValue, !seededSignature.isEmpty {
        try await sink.updateReasoningSignature(Data(seededSignature.utf8), entryID: entryID)
      }

      activeSteps[index] = .thought(PendingThought(entryID: entryID, globalIndex: globalIndex, rawStep: step))

    case "model_output":
      let entryID = isStructuredOutput ? structuredResponseEntryID : freeTextResponseEntryID
      let seededText =
        Self.extractBlocksText(from: step["content"])
        + (step["text"]?.stringValue ?? "")
      let suppressIncremental = isStructuredOutput && hasCompleteStructuredValue

      if !seededText.isEmpty {
        if isStructuredOutput {
          if !suppressIncremental {
            try await sink.replaceResponseText(
              pendingStructuredPrefix + seededText,
              entryID: entryID,
              segmentID: structuredSegmentID,
            )
          }
        } else {
          try await sink.appendResponseText(seededText, entryID: entryID)
        }
      }

      let pending = GeminiPendingModelOutput(
        entryID: entryID,
        globalIndex: globalIndex,
        rawStep: step,
        text: seededText,
        suppressIncrementalStreaming: suppressIncremental,
      )
      pending.ingestSeededBlocks(from: step["content"])
      activeSteps[index] = .modelOutput(pending)

    case "function_call":
      let rawID = step["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
      let callID = rawID.flatMap { $0.isEmpty ? nil : $0 } ?? "call_\(UUID().uuidString.lowercased())"
      let name = step["name"]?.stringValue ?? ""
      let initialArgsObj = step["arguments"]?.objectValue
      let initialArgsStr = step["arguments"]?.stringValue
      if let arguments = step["arguments"], !arguments.isNull, initialArgsObj == nil, initialArgsStr == nil {
        stepValidationError = GeneratedContent.ParsingError(
          rawContent: arguments.encodedString(),
          debugDescription: "Expected a JSON object or encoded object for Gemini tool arguments.",
        )
        return
      }

      activeSteps[index] = .functionCall(
        globalIndex: globalIndex,
        rawStep: step,
        callID: callID,
        name: name,
        initialArgumentsObject: initialArgsObj,
        argumentsBuffer: initialArgsStr ?? "",
      )

    case "google_search_call", "url_context_call", "code_execution_call", "file_search_call", "google_maps_call":
      if let toolKind = GeminiInteractionsModel.HostedToolKind(rawValue: String(stepType.dropLast("_call".count))) {
        activeSteps[index] = .hostedToolCall(globalIndex: globalIndex, toolKind: toolKind, rawStep: step)
      } else {
        activeSteps[index] = .unknown
      }

    case "google_search_result", "url_context_result", "code_execution_result", "file_search_result",
      "google_maps_result":
      if let toolKind = GeminiInteractionsModel.HostedToolKind(rawValue: String(stepType.dropLast("_result".count))) {
        activeSteps[index] = .hostedToolResult(globalIndex: globalIndex, toolKind: toolKind, rawStep: step)
      } else {
        activeSteps[index] = .unknown
      }

    default:
      activeSteps[index] = .unknown
    }
  }

  private func handleStepDelta(index: Int, delta: JSONObject) async throws {
    guard stepValidationError == nil else { return }
    let deltaType = delta["type"]?.stringValue?.lowercased() ?? ""

    // Lazily initialize step if server omitted `step.start`.
    if activeSteps[index] == nil {
      switch deltaType {
      case "thought_summary", "thought_signature":
        try await handleStepStart(index: index, step: JSONObject([("type", .string("thought"))]))
      case "text", "text_annotation_delta", "image", "audio":
        try await handleStepStart(index: index, step: JSONObject([("type", .string("model_output"))]))
      case "arguments_delta":
        try await handleStepStart(index: index, step: JSONObject([("type", .string("function_call"))]))
      case "google_search_call", "url_context_call", "code_execution_call", "file_search_call", "google_maps_call",
        "google_search_result", "url_context_result", "code_execution_result", "file_search_result",
        "google_maps_result":
        try await handleStepStart(index: index, step: JSONObject([("type", .string(deltaType))]))
      default:
        return
      }
    }

    guard let current = activeSteps[index] else { return }

    switch (current, deltaType) {
    case (.thought(let thought), "thought_summary"):
      // A delta is a whole summary item, not a fragment of a single text block.
      let block: JSONValue
      if let content = delta["content"], !content.isNull {
        block = content
      } else if let text = delta["text"]?.stringValue, !text.isEmpty {
        block = ["type": "text", "text": .string(text)]
      } else {
        return
      }
      thought.summaryDeltas.append(block)
      try await sink.appendReasoningText(Self.extractBlocksText(from: block), entryID: thought.entryID)

    case (.thought(let thought), "thought_signature"):
      guard let signature = delta["signature"]?.stringValue, !signature.isEmpty else { return }
      try await sink.updateReasoningSignature(Data(signature.utf8), entryID: thought.entryID)
      thought.rawStep["signature"] = .string(signature)

    case (.modelOutput(let output), "text"), (.modelOutput(let output), "text_annotation_delta"):
      if deltaType == "text_annotation_delta", let added = delta["annotations"]?.arrayValue {
        output.appendAnnotationDelta(added)
      }
      let chunk = deltaType == "text" ? delta["text"]?.stringValue ?? "" : ""
      if !chunk.isEmpty {
        output.appendTextDelta(chunk)
        if isStructuredOutput {
          if !output.suppressIncrementalStreaming {
            try await sink.replaceResponseText(
              pendingStructuredPrefix + output.text,
              entryID: output.entryID,
              segmentID: structuredSegmentID,
            )
          }
        } else {
          try await sink.appendResponseText(chunk, entryID: output.entryID)
        }
      }

    case (.modelOutput(let output), "image"):
      output.ingestImageBlock(delta)

    case (.modelOutput(let output), "audio"):
      output.ingestAudioBlock(delta)

    case (
      .functionCall(let globalIndex, let rawStep, let callID, var name, let initialObj, var buffer),
      "arguments_delta",
    ):
      if let deltaName = delta["name"]?.stringValue,
        !deltaName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        name = deltaName
      }
      let arguments = delta["arguments"].flatMap { $0.isNull ? nil : $0 } ?? delta["delta"]
      if let arguments, !arguments.isNull {
        guard let chunk = arguments.stringValue else {
          stepValidationError = RemoteModelError.incompatibleEndpoint(
            statusCode: sink.responseStatusCode,
            message: "Expected string fragments for Gemini function_call arguments.",
          )
          return
        }
        buffer.append(chunk)
      }
      activeSteps[index] = .functionCall(
        globalIndex: globalIndex,
        rawStep: rawStep,
        callID: callID,
        name: name,
        initialArgumentsObject: initialObj,
        argumentsBuffer: buffer,
      )

    case (.hostedToolCall(let globalIndex, let toolKind, var rawStep), _):
      GeminiDataEntryBuilder.mergeHostedStepDelta(delta, into: &rawStep)
      rawStep["type"] = .string("\(toolKind.rawValue)_call")
      activeSteps[index] = .hostedToolCall(globalIndex: globalIndex, toolKind: toolKind, rawStep: rawStep)

    case (.hostedToolResult(let globalIndex, let toolKind, var rawStep), _):
      GeminiDataEntryBuilder.mergeHostedStepDelta(delta, into: &rawStep)
      rawStep["type"] = .string("\(toolKind.rawValue)_result")
      activeSteps[index] = .hostedToolResult(globalIndex: globalIndex, toolKind: toolKind, rawStep: rawStep)

    default:
      // Forward-compatible: unknown delta types are silently ignored.
      break
    }
  }

  private func validateImageFormat(_ image: CapturedDataEntry) -> Bool {
    guard image.contentTypeIdentifier != nil else {
      stepValidationError = RemoteModelError.incompatibleEndpoint(
        statusCode: sink.responseStatusCode, message: "Unsupported Gemini image MIME type.",
      )
      return false
    }
    return true
  }

  private func emitFinalMedia(_ entry: CapturedDataEntry) async throws -> Bool {
    do {
      try await sink.updateDataEntry(entry, entryID: entry.id, isFinalMedia: true)
      didEmitFinalMedia = true
      return true
    } catch let error as RemoteModelError {
      switch error {
      case .unsupportedEnvironment, .incompatibleEndpoint:
        stepValidationError = error
        return false
      default:
        throw error
      }
    }
  }

  private func handleStepStop(index: Int, incomplete: Bool = false) async throws {
    guard stepValidationError == nil, let step = activeSteps.removeValue(forKey: index) else {
      return
    }

    switch step {
    case .thought(let thought):
      var rawStep = thought.rawStep
      if !thought.summaryDeltas.isEmpty {
        var blocks: [JSONValue] = []
        if let seeded = rawStep["summary"], !seeded.isNull {
          blocks = seeded.arrayValue ?? [seeded]
        }
        blocks.append(contentsOf: thought.summaryDeltas)
        rawStep["summary"] = .array(blocks)
      }
      let signed = rawStep["signature"]?.stringValue?.isEmpty == false
      guard
        signed || rawStep["summary"]?.arrayValue?.isEmpty == false
          || !Self.extractBlocksText(from: rawStep["summary"]).isEmpty
      else { return }
      if let metadata = makeStepRecordContent(steps: [(at: thought.globalIndex, step: rawStep)]) {
        try await sink.updateReasoningMetadata([GeminiStepMetadata.key: metadata], entryID: thought.entryID)
      }

    case .modelOutput(let output):
      if output.hasUnfinishedAudio(interactionIncomplete: incomplete) {
        stepValidationError = UnfinishedAudio()
        return
      }
      guard !output.hasInvalidImageData, let audio = output.finalizedAudio() else {
        stepValidationError = RemoteModelError.incompatibleEndpoint(
          statusCode: sink.responseStatusCode, message: "Invalid Gemini media data or conflicting audio format.",
        )
        return
      }
      let entryID = output.entryID
      let globalIndex = output.globalIndex
      let text = output.text
      let annotations = output.allAnnotations
      let hasTextStep = !text.isEmpty || !annotations.isEmpty

      let replacedStructuredResponse =
        isStructuredOutput && output.suppressIncrementalStreaming && !Self.isEmptyStructuredStep(text)
      if isStructuredOutput, !output.suppressIncrementalStreaming || !Self.isEmptyStructuredStep(text) {
        let combined = pendingStructuredPrefix + text
        finalStructuredText = combined
        let value = try? JSONValue.parse(combined)
        hasCompleteStructuredValue = value != nil && value?.objectValue?.isEmpty != true
        pendingStructuredPrefix = value == nil ? combined : ""
        if output.suppressIncrementalStreaming {
          try await sink.replaceResponseText(combined, entryID: entryID, segmentID: structuredSegmentID)
        }
      }

      // Emit inline media entries first so mixed text+media steps can reference them in exact block order.
      var imageEntryIDs: [String] = []
      imageEntryIDs.reserveCapacity(output.images.count)
      let standaloneMediaReplay = hasTextStep ? nil : (canonicalOrigin, turnID, globalIndex)
      for (imgIdx, image) in output.images.enumerated() {
        let imgEntryID = "\(turnID)_image_\(globalIndex)_\(imgIdx)"
        imageEntryIDs.append(imgEntryID)
        if let entry = GeminiDataEntryBuilder.makeImageEntry(
          id: imgEntryID,
          data: image.data,
          mimeType: image.mimeType,
          source: "model_output",
          extraBlockFields: image.extra,
          replayContext: standaloneMediaReplay,
        ) {
          guard validateImageFormat(entry), try await emitFinalMedia(entry) else { return }
        }
      }

      var audioReplay: (entryID: String, mimeType: String)?
      if !audio.data.isEmpty {
        let audioEntryID = "\(turnID)_audio_\(globalIndex)"
        if let entry = GeminiDataEntryBuilder.makeAudioEntry(
          id: audioEntryID,
          data: audio.data,
          format: audio.format,
          mimeType: audio.mimeType,
          sampleRate: output.audioSampleRate,
          channels: output.audioChannels,
          extraBlockFields: output.audioExtra,
          replayContext: standaloneMediaReplay,
        ) {
          guard try await emitFinalMedia(entry) else { return }
          audioReplay = (audioEntryID, audio.mimeType)
        }
      }

      if hasTextStep {
        if replacedStructuredResponse {
          accumulatedResponseText = ""
          accumulatedAnnotations.removeAll(keepingCapacity: true)
        }
        let baseByteOffset = accumulatedResponseText.utf8.count
        accumulatedResponseText.append(text)
        if !annotations.isEmpty {
          accumulatedAnnotations.append(
            contentsOf: GeminiDataEntryBuilder.shiftedAnnotations(annotations, byByteOffset: baseByteOffset)
          )
        }

        // Persist an ordered block shell referencing media entries by ID (exact order, zero byte duplication).
        var verbatim = output.rawStep
        verbatim["type"] = .string("model_output")
        let orderedBlocks = output.buildOrderedReplayBlocks(
          imageEntryIDs: imageEntryIDs, audio: audioReplay,
        )
        if !orderedBlocks.isEmpty {
          verbatim["content"] = .array(orderedBlocks)
        } else {
          verbatim["content"] = .array([.object(["type": .string("text"), "text": .string(text)])])
        }
        recordedResponseSteps.append((at: globalIndex, step: verbatim))

        if sink.didEmitResponseText || !text.isEmpty {
          if let metadata = makeStepRecordContent(steps: recordedResponseSteps) {
            try await sink.updateResponseMetadata([GeminiStepMetadata.key: metadata], entryID: entryID)
          }
        }
      }

    case .functionCall(let globalIndex, let rawStep, let callID, let name, let initialObj, let buffer):
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        stepValidationError = RemoteModelError.incompatibleEndpoint(
          statusCode: sink.responseStatusCode,
          message: "Gemini function_call step omitted its tool name.",
        )
        return
      }
      let argsObject: JSONObject
      do {
        if buffer.isEmpty, let initialObj {
          argsObject = initialObj
        } else {
          argsObject = try JSONObject.parse(buffer)
        }
      } catch {
        stepValidationError = GeneratedContent.ParsingError(
          rawContent: buffer,
          underlyingError: error,
          debugDescription: "Malformed JSON object in Gemini function_call arguments.",
        )
        return
      }

      let argsString = argsObject.encodedString()
      do {
        try schemas.validateToolArguments(argsString, forToolNamed: name)
      } catch {
        stepValidationError = error
        return
      }
      var verbatim = rawStep
      verbatim["type"] = .string("function_call")
      verbatim["id"] = .string(callID)
      verbatim["name"] = .string(name)
      verbatim["arguments"] = .object(argsObject)

      // A step.stop is not authorization to run a tool: the interaction can still fail.
      pendingToolCalls.append(
        PendingToolCall(
          id: callID, name: name, arguments: argsString,
          metadata: makeStepRecordContent(steps: [(at: globalIndex, step: verbatim)]),
        ))

    case .hostedToolCall(let globalIndex, let toolKind, let rawStep):
      let callID = rawStep["id"]?.stringValue ?? "\(toolKind.rawValue)_\(globalIndex)"
      pendingHostedCalls[callID] = (toolKind: toolKind, at: globalIndex, step: rawStep)
      pendingHostedCallOrder.append(callID)

    case .hostedToolResult(let globalIndex, let toolKind, let rawStep):
      let callID = rawStep["call_id"]?.stringValue
      let matchedCall = callID.flatMap { pendingHostedCalls.removeValue(forKey: $0) }
      let entryID = "\(turnID)_hosted_\(globalIndex)"
      guard
        let built = GeminiDataEntryBuilder.makeHostedToolOutput(
          entryID: entryID,
          toolKind: toolKind,
          callStep: matchedCall.map { (at: $0.at, step: $0.step) },
          resultStep: (at: globalIndex, step: rawStep),
          canonicalOrigin: canonicalOrigin,
          turnID: turnID,
        )
      else {
        stepValidationError = RemoteModelError.incompatibleEndpoint(
          statusCode: sink.responseStatusCode, message: "Invalid Base64 in Gemini code execution image.",
        )
        return
      }
      guard built.inlineImages.allSatisfy(validateImageFormat) else { return }
      if let entry = built.entry {
        try await sink.updateDataEntry(entry, entryID: entryID)
      }
      for inlineImage in built.inlineImages {
        guard try await emitFinalMedia(inlineImage) else { return }
      }

    case .unknown:
      break
    }
  }

  private func handleInteractionCompleted(
    _ root: JSONObject,
    isUnary: Bool,
    attempt: RemoteHTTPAttempt,
  ) async throws -> HopOutcome {
    let nested = root["interaction"]?.objectValue
    let interaction = nested ?? root
    if WireErrorFamily.gemini.hasCancellationStatus(in: root) {
      throw CancellationError()
    }
    let statuses = RemoteHTTPClient.completionStatuses(in: root, nested: nested)
    let explicitError = WireErrorFamily.gemini.hasExplicitEmbeddedError(in: root)
    if explicitError || WireErrorFamily.gemini.hasFailureStatus(in: root)
      || WireErrorFamily.gemini.hasFlatErrorEnvelope(in: interaction, unlessPresent: ["steps"])
    {
      // Only a bare native failed interaction has the legacy transient retry semantics.
      if !explicitError, statuses.contains("failed"),
        ![root, interaction].contains(where: { object in
          WireErrorFamily.gemini.hasFlatErrorEnvelope(in: object) || object["code"]?.isNull == false
            || object["status_code"]?.isNull == false || object["status"]?.intValue != nil
        })
      {
        throw attempt.decodeEmbeddedError(from: [
          "error": ["code": "server_error", "message": "Gemini interaction failed."]
        ])
      }
      throw attempt.decodeEmbeddedError(from: root)
    }
    if statuses.contains("in_progress") || statuses.contains("queued") {
      throw RemoteModelError.responseInterrupted(message: "Gemini interaction was still pending at completion.")
    }

    let incomplete = statuses.contains("incomplete")
    if isUnary, let steps = interaction["steps"]?.arrayValue {
      for (index, stepValue) in steps.enumerated() {
        guard let step = stepValue.objectValue else { continue }
        try await handleStepStart(index: index, step: step)
        try await handleStepStop(index: index, incomplete: incomplete && index == steps.indices.last)
      }
    }

    // Flush any open steps in index order if `step.stop` was omitted by the server.
    let openIndices = activeSteps.keys.sorted()
    for index in openIndices {
      try await handleStepStop(index: index, incomplete: incomplete)
    }

    if statuses.isEmpty, !pendingToolCalls.isEmpty {
      throw RemoteModelError.responseInterrupted(
        message: "Gemini omitted the interaction status for pending tool calls.")
    }
    if let usage = GeminiInteractionsUsage(from: interaction["usage"]?.objectValue ?? root["usage"]?.objectValue) {
      accumulatedUsage.formAccumulate(usage)
      hasUsage = true
    }
    if stepValidationError is UnfinishedAudio {
      if incomplete {
        if isStructuredOutput { return .completed(status: "incomplete") }
        throw RemoteModelError.responseInterrupted(message: "Gemini audio generation did not complete.")
      }
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: sink.responseStatusCode, message: "Invalid Base64 in Gemini audio.",
      )
    }
    if let stepValidationError { throw stepValidationError }
    if incomplete { return .completed(status: "incomplete") }
    if statuses.contains("requires_continuation") {
      // A number such as "3" can be valid JSON and still be the prefix of "3.14".
      if let prefix = finalStructuredText, (try? JSONValue.parse(prefix))?.doubleValue != nil {
        pendingStructuredPrefix = prefix
      }
      let token = interaction["continuation_token"]?.stringValue ?? root["continuation_token"]?.stringValue
      return .requiresContinuation(token: token)
    }
    return .completed(status: statuses.first ?? "completed")
  }

  // MARK: - Helpers

  private static func isEmptyStructuredStep(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (try? JSONObject.parse(text))?.isEmpty == true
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
