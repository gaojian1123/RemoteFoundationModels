package import Foundation
package import RemoteFoundationModelsCore

/// Identifies which OpenAI wire protocol dialect is executing the current turn.
package enum OpenAIWireProtocol: String, Sendable, Hashable {
  case chatCompletions = "chat_completions"
  case responses = "responses"
}

/// Wire schema encoding policy resolved for an inference turn.
///
/// Client-side validation always runs against the original `GenerationSchema`,
/// regardless of wire strictness, constraint encoding, or envelope wrapping.
package struct OpenAISchemaPolicy: Sendable, Equatable {
  package var outputEncoding: PreparedGenerationSchema.Encoding
  package var toolEncoding: PreparedGenerationSchema.Encoding
  package var wrapsNonObjectRoots: Bool

  package init(
    outputEncoding: PreparedGenerationSchema.Encoding,
    toolEncoding: PreparedGenerationSchema.Encoding,
    wrapsNonObjectRoots: Bool,
  ) {
    self.outputEncoding = outputEncoding
    self.toolEncoding = toolEncoding
    self.wrapsNonObjectRoots = wrapsNonObjectRoots
  }
}

/// Context supplied to `OpenAICompatibleExtension.prepareRequest(_:context:)`.
package struct OpenAIRequestPreparationContext: Sendable {
  package let wireProtocol: OpenAIWireProtocol
  package let modelID: String
  package let isStreaming: Bool
  package let origin: String
  package let hasStructuredOutput: Bool
  package let hasTools: Bool

  package init(
    wireProtocol: OpenAIWireProtocol,
    modelID: String,
    isStreaming: Bool,
    origin: String,
    hasStructuredOutput: Bool,
    hasTools: Bool,
  ) {
    self.wireProtocol = wireProtocol
    self.modelID = modelID
    self.isStreaming = isStreaming
    self.origin = origin
    self.hasStructuredOutput = hasStructuredOutput
    self.hasTools = hasTools
  }
}

/// Collision-safe slot identifying an assembled Chat Completions tool call.
package struct OpenAIToolCallSlot: Sendable, Hashable, Comparable {
  package let index: Int
  package let order: Int

  package init(index: Int, order: Int) {
    self.index = index
    self.order = order
  }

  package static func < (lhs: Self, rhs: Self) -> Bool {
    if lhs.index != rhs.index { return lhs.index < rhs.index }
    return lhs.order < rhs.order
  }
}

/// One raw tool call delta paired with its core-resolved collision-safe slot.
package struct OpenAIStreamToolCallDelta: Sendable {
  package let slot: OpenAIToolCallSlot
  package let rawObject: JSONObject

  package init(slot: OpenAIToolCallSlot, rawObject: JSONObject) {
    self.slot = slot
    self.rawObject = rawObject
  }
}

/// Incremental text or reasoning delta returned by an `OpenAIStreamExtension`.
///
/// Extensions never emit directly to `LanguageModelExecutorGenerationChannel`; core routes
/// these deltas through `GenerationChannelSink` to retain exclusive ownership of the
/// Committed Output Barrier.
package enum OpenAIExtensionStreamDelta: Sendable, Equatable {
  case reasoning(String)
  case text(String)
}

/// Per-frame output returned by `OpenAIStreamExtension.ingest(payload:streaming:toolCalls:)`.
package struct OpenAIStreamExtensionUpdate: Sendable, Equatable {
  package var deltas: [OpenAIExtensionStreamDelta]
  /// Set to `true` when the extension already processed `delta["content"]` / `message["content"]`
  /// and emitted any answer text through `deltas`.
  package var handledMessageContent: Bool

  package init(
    deltas: [OpenAIExtensionStreamDelta] = [],
    handledMessageContent: Bool = false,
  ) {
    self.deltas = deltas
    self.handledMessageContent = handledMessageContent
  }
}

/// Finalized per-attempt result returned by `OpenAIStreamExtension.finalize()`.
package struct OpenAIExtensionTurnResult: Sendable {
  package var servedModelID: String?
  package var reasoningSignature: Data?
  package var reasoningReplayMetadata: [String: String]
  package var toolCallReplayMetadata: [OpenAIToolCallSlot: [String: String]]
  package var responseMetadata: (any Sendable)?

  package init(
    servedModelID: String? = nil,
    reasoningSignature: Data? = nil,
    reasoningReplayMetadata: [String: String] = [:],
    toolCallReplayMetadata: [OpenAIToolCallSlot: [String: String]] = [:],
    responseMetadata: (any Sendable)? = nil,
  ) {
    self.servedModelID = servedModelID
    self.reasoningSignature = reasoningSignature
    self.reasoningReplayMetadata = reasoningReplayMetadata
    self.toolCallReplayMetadata = toolCallReplayMetadata
    self.responseMetadata = responseMetadata
  }
}

/// Per-attempt stateful stream/unary decoder created by `OpenAICompatibleExtension`.
package protocol OpenAIStreamExtension: Sendable {
  mutating func ingest(
    payload: JSONObject,
    streaming: Bool,
    toolCalls: [OpenAIStreamToolCallDelta],
  ) -> OpenAIStreamExtensionUpdate

  mutating func finish() -> [OpenAIExtensionStreamDelta]

  func finalize() -> OpenAIExtensionTurnResult
}

extension OpenAIStreamExtension {
  package mutating func finish() -> [OpenAIExtensionStreamDelta] { [] }
  package func finalize() -> OpenAIExtensionTurnResult { OpenAIExtensionTurnResult() }
}

/// One historical reasoning entry whose `CanonicalOrigin` already matched the current turn.
package struct OpenAIReplayReasoningEntry: Sendable {
  package let transcriptIndex: Int
  package let wireOrder: Int
  package let hasEncodedInCore: Bool
  package let plainText: String
  package let signature: Data?
  package let metadata: [String: String]
  package let source: BridgedGenerationRequest.AssistantTurn.Item

  package init(
    transcriptIndex: Int,
    wireOrder: Int,
    hasEncodedInCore: Bool = false,
    plainText: String,
    signature: Data?,
    metadata: [String: String],
    source: BridgedGenerationRequest.AssistantTurn.Item,
  ) {
    self.transcriptIndex = transcriptIndex
    self.wireOrder = wireOrder
    self.hasEncodedInCore = hasEncodedInCore
    self.plainText = plainText
    self.signature = signature
    self.metadata = metadata
    self.source = source
  }
}

/// One ordered Responses replay record pairing its wire object with its replay order and transcript source.
package struct OpenAIResponsesReplayRecord: Sendable {
  package var wireOrder: Int
  package var item: JSONObject
  package var source: BridgedGenerationRequest.AssistantTurn.Item

  package init(
    wireOrder: Int,
    item: JSONObject,
    source: BridgedGenerationRequest.AssistantTurn.Item,
  ) {
    self.wireOrder = wireOrder
    self.item = item
    self.source = source
  }
}

/// One historical tool call supplied to `OpenAICompatibleExtension.encodeReplay(_:context:)`.
///
/// `metadata` is populated only when `isSameOrigin` is `true`, enforcing strict Canonical Origin
/// isolation inside core.
package struct OpenAIReplayToolCall: Sendable {
  package let index: Int
  package let callID: String
  package let toolName: String
  package let isSameOrigin: Bool
  package let metadata: [String: String]

  package init(
    index: Int,
    callID: String,
    toolName: String,
    isSameOrigin: Bool,
    metadata: [String: String],
  ) {
    self.index = index
    self.callID = callID
    self.toolName = toolName
    self.isSameOrigin = isSameOrigin
    self.metadata = metadata
  }
}

/// Context supplied to `OpenAICompatibleExtension.encodeReplay(_:context:)`.
package struct OpenAIReplayContext: Sendable {
  package let wireProtocol: OpenAIWireProtocol
  package let origin: String
  package let allowsReasoningReplay: Bool
  package let sameOriginReasonings: [OpenAIReplayReasoningEntry]
  package let toolCalls: [OpenAIReplayToolCall]
  package let hasReplayedAudioID: Bool

  package init(
    wireProtocol: OpenAIWireProtocol,
    origin: String,
    allowsReasoningReplay: Bool,
    sameOriginReasonings: [OpenAIReplayReasoningEntry],
    toolCalls: [OpenAIReplayToolCall],
    hasReplayedAudioID: Bool,
  ) {
    self.wireProtocol = wireProtocol
    self.origin = origin
    self.allowsReasoningReplay = allowsReasoningReplay
    self.sameOriginReasonings = sameOriginReasonings
    self.toolCalls = toolCalls
    self.hasReplayedAudioID = hasReplayedAudioID
  }
}

/// Mutable wire payload representing one historical assistant turn for same-origin replay encoding.
package struct OpenAIReplayPayload: Sendable {
  package var chatAssistantMessage: JSONObject?
  package var chatContentPrefix: String?
  package var hasReplayedReasoning: Bool
  package var responsesItems: [OpenAIResponsesReplayRecord]

  package init(
    chatAssistantMessage: JSONObject? = nil,
    chatContentPrefix: String? = nil,
    hasReplayedReasoning: Bool = false,
    responsesItems: [OpenAIResponsesReplayRecord] = [],
  ) {
    self.chatAssistantMessage = chatAssistantMessage
    self.chatContentPrefix = chatContentPrefix
    self.hasReplayedReasoning = hasReplayedReasoning
    self.responsesItems = responsesItems
  }
}

/// Runtime response metadata observer stored on the model alongside `TokenUsageObserver`
/// (outside `Executor.Configuration`).
package typealias OpenAIResponseMetadataObserver = @Sendable (any Sendable) -> Void

/// Four-hook dialect extension seam plugged into `OpenAITurnDriver` via `package` initializers
/// on `OpenAIChatCompletionsModel` and `OpenAIResponsesModel`.
package protocol OpenAICompatibleExtension: Sendable, Hashable {
  /// Validates static extension configuration before authentication or HTTP dispatch.
  func validateConfiguration(modelID: String) throws

  /// Normalizes a requested or served model identifier for Canonical Origin comparison.
  func canonicalOriginModelID(for modelID: String) -> String

  /// Resolves the effective reasoning replay scope for transcript bridging.
  func effectiveReasoningScope(base: ReasoningReplayScope?) -> ReasoningReplayScope?

  /// Hook 1: Adjusts wire schema strictness, constraint encoding, and non-object root wrapping.
  func schemaPolicy(for base: OpenAISchemaPolicy) -> OpenAISchemaPolicy

  /// Hook 2: Mutates the structured JSON request body before single-pass serialization.
  func prepareRequest(
    _ body: inout JSONObject,
    context: OpenAIRequestPreparationContext,
  ) throws

  /// Hook 3: Creates a fresh per-attempt single-pass stream/unary extension decoder, or `nil`.
  func makeStreamExtension(wireProtocol: OpenAIWireProtocol) -> (any OpenAIStreamExtension)?

  /// Hook 4: Encodes same-origin replay fields on a historical assistant turn.
  func encodeReplay(
    _ payload: inout OpenAIReplayPayload,
    context: OpenAIReplayContext,
  )
}

extension OpenAICompatibleExtension {
  package func validateConfiguration(modelID: String) throws {}
  package func canonicalOriginModelID(for modelID: String) -> String { modelID }
  package func effectiveReasoningScope(base: ReasoningReplayScope?) -> ReasoningReplayScope? { base }
  package func schemaPolicy(for base: OpenAISchemaPolicy) -> OpenAISchemaPolicy { base }
  package func prepareRequest(_ body: inout JSONObject, context: OpenAIRequestPreparationContext) throws {}
  package func makeStreamExtension(wireProtocol: OpenAIWireProtocol) -> (any OpenAIStreamExtension)? { nil }
  package func encodeReplay(_ payload: inout OpenAIReplayPayload, context: OpenAIReplayContext) {}
}

/// Pure-value, type-erased `Sendable & Hashable` wrapper stored inside `Executor.Configuration`.
package struct AnyOpenAICompatibleExtension: Sendable, Hashable {
  package let base: any OpenAICompatibleExtension

  package init<E: OpenAICompatibleExtension>(_ wireExtension: E) {
    self.base = wireExtension
  }

  package func `as`<E: OpenAICompatibleExtension>(_ type: E.Type) -> E? {
    base as? E
  }

  package static func == (lhs: Self, rhs: Self) -> Bool {
    func equals<L: OpenAICompatibleExtension>(_ left: L, _ right: any OpenAICompatibleExtension) -> Bool {
      guard let right = right as? L else { return false }
      return left == right
    }
    return equals(lhs.base, rhs.base)
  }

  package func hash(into hasher: inout Hasher) {
    hasher.combine(ObjectIdentifier(type(of: base)))
    base.hash(into: &hasher)
  }
}
