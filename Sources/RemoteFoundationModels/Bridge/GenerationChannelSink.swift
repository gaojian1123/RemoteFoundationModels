import Foundation
import FoundationModels
import Synchronization

/// Concurrency-safe sink wrapping `LanguageModelExecutorGenerationChannel` with a single commit
/// chokepoint, one-way output-commit tracking, entry ID bookkeeping, and protocol-aligned usage routing.
final class GenerationChannelSink: Sendable {
  private struct State: Sendable {
    var hasCommittedOutput = false
    var lastResponseEntryID: String?
    var lastToolCallsEntryID: String?
    var lastReasoningEntryID: String?
    var didEmitResponseText = false
    var didEmitToolCalls = false
    var attempt: RemoteHTTPAttempt?
  }

  private let channel: LanguageModelExecutorGenerationChannel
  private let state: Mutex<State>

  init(channel: LanguageModelExecutorGenerationChannel) {
    self.channel = channel
    self.state = Mutex(State())
  }

  // MARK: - Observed State

  var hasCommittedOutput: Bool {
    state.withLock { $0.hasCommittedOutput }
  }

  var lastResponseEntryID: String? {
    state.withLock { $0.lastResponseEntryID }
  }

  var didEmitResponseText: Bool {
    state.withLock { $0.didEmitResponseText }
  }

  var didEmitToolCalls: Bool {
    state.withLock { $0.didEmitToolCalls }
  }

  // Deferred tool calls still belong to the last response, even after its stream reached EOF.
  func bind(to attempt: RemoteHTTPAttempt) {
    state.withLock { $0.attempt = attempt }
  }

  func checkCancellation() throws {
    try state.withLock(\.attempt)?.checkCancellation()
  }

  var responseStatusCode: Int? {
    state.withLock(\.attempt)?.responseStatusCode
  }

  // MARK: - Reasoning Events

  func appendReasoningText(
    _ text: String,
    entryID: String,
    segmentID: String? = nil,
    tokenCount: Int = 1,
  ) async throws {
    guard !text.isEmpty else { return }
    try await send(
      .reasoning(
        entryID: entryID,
        action: .appendText(text, segmentID: segmentID, tokenCount: tokenCount),
      ),
      updating: { state in
        state.lastReasoningEntryID = entryID
      },
    )
  }

  func updateReasoningSignature(
    _ signature: Data,
    entryID: String,
    tokenCount: Int = 0,
  ) async throws {
    guard !signature.isEmpty else { return }
    try await send(
      .reasoning(
        entryID: entryID,
        action: .updateSignature(signature, tokenCount: tokenCount),
      ),
      updating: { state in
        state.lastReasoningEntryID = entryID
      },
    )
  }

  func updateReasoningMetadata(
    _ metadata: [String: any ConvertibleToGeneratedContent],
    entryID: String,
  ) async throws {
    guard !metadata.isEmpty else { return }
    try await send(
      .reasoning(
        entryID: entryID,
        action: .updateMetadata(metadata),
      ),
      updating: { state in
        state.lastReasoningEntryID = entryID
      },
    )
  }

  // MARK: - Response Events

  func appendResponseText(
    _ text: String,
    entryID: String,
    segmentID: String? = nil,
    tokenCount: Int = 1,
  ) async throws {
    guard !text.isEmpty else { return }
    try await send(
      .response(
        entryID: entryID,
        action: .appendText(text, segmentID: segmentID, tokenCount: tokenCount),
      ),
      updating: { state in
        state.lastResponseEntryID = entryID
        state.didEmitResponseText = true
      },
    )
  }

  func replaceResponseText(
    _ text: String,
    entryID: String,
    segmentID: String? = nil,
    tokenCount: Int = 1,
  ) async throws {
    try await send(
      .response(
        entryID: entryID,
        action: .replaceTextSegment(text, segmentID: segmentID, tokenCount: tokenCount),
      ),
      updating: { state in
        state.lastResponseEntryID = entryID
        state.didEmitResponseText = true
      },
    )
  }

  func updateResponseMetadata(
    _ metadata: [String: any ConvertibleToGeneratedContent],
    entryID: String,
  ) async throws {
    guard !metadata.isEmpty else { return }
    try await send(
      .response(
        entryID: entryID,
        action: .updateMetadata(metadata),
      ),
      updating: { state in
        state.lastResponseEntryID = entryID
      },
    )
  }

  /// Emits an empty response text entry so FoundationModels accepts pure-media turns and attaches usage.
  func emitEmptyResponseText(entryID: String) async throws {
    try await send(
      .response(
        entryID: entryID,
        action: .appendText("", segmentID: nil, tokenCount: 0),
      ),
      updating: { state in
        state.lastResponseEntryID = entryID
        state.didEmitResponseText = true
      },
    )
  }

  // MARK: - Data Entry Events

  func updateDataEntry(_ entry: CapturedDataEntry, entryID: String, isFinalMedia: Bool = false) async throws {
    #if canImport(FoundationModels, _version: 2.1.14)
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        if isFinalMedia {
          throw RemoteModelError.unsupportedEnvironment(
            message: "Delivering generated media data entries requires OS 27.2 or later."
          )
        }
        return
      }
      guard let contentType = entry.resolvedContentType else {
        if isFinalMedia {
          throw RemoteModelError.incompatibleEndpoint(
            statusCode: responseStatusCode,
            message: "Unsupported media content type for transcript data entry.",
          )
        }
        return
      }
      let metadata = (try? GeneratedContent(json: entry.metadataJSON)) ?? GeneratedContent(properties: [:])
      try await send(
        .data(
          entryID: entryID,
          action: .update(contentType: contentType, content: entry.content, metadata: metadata),
        )
      )
    #else
      if isFinalMedia {
        throw RemoteModelError.unsupportedEnvironment(
          message: "Delivering generated media data entries requires rebuilding with Xcode 27.2 or later."
        )
      }
    #endif
  }

  // MARK: - Tool Call Events

  func emitToolCall(
    entryID: String,
    callID: String,
    name: String,
    arguments: String,
    tokenCount: Int = 1,
    metadata: [String: any ConvertibleToGeneratedContent] = [:],
  ) async throws {
    try await send(
      .toolCalls(
        entryID: entryID,
        action: .toolCall(
          id: callID,
          name: name,
          action: .appendArguments(arguments, tokenCount: tokenCount),
        ),
      ),
      updating: { state in
        state.lastToolCallsEntryID = entryID
        state.didEmitToolCalls = true
      },
    )
    if !metadata.isEmpty {
      try await send(
        .toolCalls(
          entryID: entryID,
          action: .toolCall(
            id: callID,
            name: name,
            action: .updateMetadata(metadata),
          ),
        )
      )
    }
  }

  // MARK: - Token Usage & Observation

  func notifyUsageObserver(_ usage: RemoteTokenUsage, observer: TokenUsageObserver?) {
    guard !usage.isZero else { return }
    observer?(usage)
  }

  func attachUsage(_ usage: RemoteTokenUsage, preferToolCalls: Bool = false) async throws {
    let input = LanguageModelExecutorGenerationChannel.Usage.Input(
      totalTokenCount: usage.inputTokens,
      cachedTokenCount: usage.cachedInputTokens,
    )
    let output = LanguageModelExecutorGenerationChannel.Usage.Output(
      totalTokenCount: usage.outputTokens,
      reasoningTokenCount: usage.reasoningTokens,
    )

    let event: LanguageModelExecutorGenerationChannel.Event? = state.withLock { state in
      if preferToolCalls {
        if let toolCallsID = state.lastToolCallsEntryID {
          return .toolCalls(entryID: toolCallsID, action: .updateUsage(input: input, output: output))
        }
        if let reasoningID = state.lastReasoningEntryID {
          return .reasoning(entryID: reasoningID, action: .updateUsage(input: input, output: output))
        }
        return nil
      }
      if let responseID = state.lastResponseEntryID {
        return .response(entryID: responseID, action: .updateUsage(input: input, output: output))
      }
      if let toolCallsID = state.lastToolCallsEntryID {
        return .toolCalls(entryID: toolCallsID, action: .updateUsage(input: input, output: output))
      }
      if let reasoningID = state.lastReasoningEntryID {
        return .reasoning(entryID: reasoningID, action: .updateUsage(input: input, output: output))
      }
      return nil
    }

    if let event {
      try await send(event)
    }
  }

  // MARK: - Single Channel Chokepoint

  private func send(
    _ event: LanguageModelExecutorGenerationChannel.Event,
    updating mutation: ((inout State) -> Void)? = nil,
  ) async throws {
    guard let attempt = state.withLock(\.attempt) else {
      preconditionFailure("Channel output requires a bound HTTP attempt.")
    }
    try attempt.checkCancellation()
    state.withLock { state in
      state.hasCommittedOutput = true
      mutation?(&state)
    }
    attempt.markCommitted()
    await channel.send(event)
  }
}
