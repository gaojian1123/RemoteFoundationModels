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
    var onCommit: (@Sendable () -> Void)?
  }

  private let channel: LanguageModelExecutorGenerationChannel
  private let state: Mutex<State>

  init(
    channel: LanguageModelExecutorGenerationChannel,
    onCommit: (@Sendable () -> Void)? = nil,
  ) {
    self.channel = channel
    self.state = Mutex(State(onCommit: onCommit))
  }

  // MARK: - Observed State

  var hasCommittedOutput: Bool {
    state.withLock { $0.hasCommittedOutput }
  }

  var lastResponseEntryID: String? {
    state.withLock { $0.lastResponseEntryID }
  }

  var lastToolCallsEntryID: String? {
    state.withLock { $0.lastToolCallsEntryID }
  }

  var lastReasoningEntryID: String? {
    state.withLock { $0.lastReasoningEntryID }
  }

  var didEmitResponseText: Bool {
    state.withLock { $0.didEmitResponseText }
  }

  var didEmitToolCalls: Bool {
    state.withLock { $0.didEmitToolCalls }
  }

  // MARK: - Commit Barrier Hook

  func setCommitObserver(_ observer: (@Sendable () -> Void)?) {
    state.withLock { $0.onCommit = observer }
  }

  func withCommitObserver<R>(
    _ observer: @escaping @Sendable () -> Void,
    _ body: () async throws -> R,
  ) async throws -> R {
    let previous = state.withLock { state -> (@Sendable () -> Void)? in
      let old = state.onCommit
      state.onCommit = observer
      return old
    }
    defer {
      state.withLock { $0.onCommit = previous }
    }
    return try await body()
  }

  // MARK: - Reasoning Events

  func appendReasoningText(
    _ text: String,
    entryID: String,
    segmentID: String? = nil,
    tokenCount: Int = 1,
  ) async {
    guard !text.isEmpty else { return }
    await send(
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
  ) async {
    guard !signature.isEmpty else { return }
    await send(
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
  ) async {
    guard !metadata.isEmpty else { return }
    await send(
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
  ) async {
    guard !text.isEmpty else { return }
    await send(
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
  ) async {
    await send(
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
  ) async {
    guard !metadata.isEmpty else { return }
    await send(
      .response(
        entryID: entryID,
        action: .updateMetadata(metadata),
      ),
      updating: { state in
        state.lastResponseEntryID = entryID
      },
    )
  }

  // MARK: - Tool Call Events

  func emitToolCall(
    entryID: String,
    callID: String,
    name: String,
    arguments: String,
    tokenCount: Int = 1,
    metadata: [String: any ConvertibleToGeneratedContent] = [:],
  ) async {
    await send(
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
      await send(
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

  func attachUsage(_ usage: RemoteTokenUsage, preferToolCalls: Bool = false) async {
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
      await send(event)
    }
  }

  // MARK: - Single Channel Chokepoint

  private func send(
    _ event: LanguageModelExecutorGenerationChannel.Event,
    updating mutation: ((inout State) -> Void)? = nil,
  ) async {
    let observer = state.withLock { state -> (@Sendable () -> Void)? in
      state.hasCommittedOutput = true
      mutation?(&state)
      return state.onCommit
    }
    observer?()
    await channel.send(event)
  }
}
