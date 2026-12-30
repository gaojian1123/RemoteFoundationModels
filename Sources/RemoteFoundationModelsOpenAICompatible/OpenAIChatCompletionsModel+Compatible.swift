import Foundation
public import RemoteFoundationModelsCore
public import RemoteFoundationModelsOpenAI

extension OpenAIChatCompletionsModel {
  /// Explicit wire variations for third-party OpenAI-compatible Chat Completions gateways.
  public struct CompatibleOptions: Sendable, Hashable {
    /// Reasoning replay dialect for third-party Chat Completions gateways.
    @nonexhaustive
    public enum ReasoningDialect: String, Sendable, Hashable, Codable {
      /// Automatically replay using the dialect captured from same-origin responses.
      case auto
      /// Replay DeepSeek-style `reasoning_content`.
      case reasoningContent
      /// Replay Groq, Ollama, and vLLM `reasoning`.
      case reasoning
      /// Replay Gemini OpenAI-compatible `extra_content.google.thought_signature`,
      /// substituting `"skip_thought_signature_validator"` on foreign-origin tool calls.
      case googleThoughtSignature

      /// Default reasoning replay dialect (`.auto`).
      public static let `default`: Self = .auto
    }

    /// Selects which historical reasoning turns to replay and which dialect to emit.
    @nonexhaustive
    public enum ReasoningReplay: Sendable, Hashable {
      /// Never send reasoning fields or thought signatures with prior assistant messages.
      case disabled
      /// Replay same-origin reasoning in the selected scope and dialect.
      case replay(scope: ReasoningReplayScope = .currentTurn, dialect: ReasoningDialect = .auto)

      var scope: ReasoningReplayScope? {
        guard case .replay(let scope, _) = self else { return nil }
        return scope
      }

      var dialect: ReasoningDialect? {
        guard case .replay(_, let dialect) = self else { return nil }
        return dialect
      }
    }

    /// Send a token limit as `max_tokens` instead of `max_completion_tokens`.
    public var usesLegacyMaxTokens: Bool
    /// Request the trailing SSE usage chunk (`stream_options: {"include_usage": true}`).
    public var includesStreamUsage: Bool
    /// Incrementally split leading `<think>` or `<thinking>` blocks when structured reasoning is absent.
    public var extractsTaggedReasoning: Bool
    /// Replay policy for outgoing historical assistant reasoning.
    public var reasoningReplay: ReasoningReplay
    /// Wire schema constraint encoding and non-object root wrapping policy.
    public var schema: OpenAICompatibleSchemaOptions

    /// Default generic Chat Completions gateway options.
    public static let `default` = Self()

    /// Creates explicit wire variations for a Chat Completions gateway without runtime probing.
    public init(
      usesLegacyMaxTokens: Bool = false,
      includesStreamUsage: Bool = true,
      extractsTaggedReasoning: Bool = false,
      reasoningReplay: ReasoningReplay = .replay(),
      schema: OpenAICompatibleSchemaOptions = .default,
    ) {
      self.usesLegacyMaxTokens = usesLegacyMaxTokens
      self.includesStreamUsage = includesStreamUsage
      self.extractsTaggedReasoning = extractsTaggedReasoning
      self.reasoningReplay = reasoningReplay
      self.schema = schema
    }
  }

  /// Generic gateway options attached to this model, or `nil` for official or OpenRouter instances.
  public var compatibleOptions: CompatibleOptions? {
    compatibleExtension(as: GenericChatCompatibleExtension.self)?.options
  }
}

extension RemoteEndpoint where API: OpenAICompatibleAPI {
  func makeCompatibleChatModel(
    id: String,
    support: ModelSupport,
    defaultOptions: OpenAIChatCompletionsModel.Options = .default,
    defaultCompatible: OpenAIChatCompletionsModel.CompatibleOptions = .default,
    interruptedFinishReasons: Set<String> = [],
    configure: (
      inout CompatibleModelConfiguration<
        OpenAIChatCompletionsModel.Options, OpenAIChatCompletionsModel.CompatibleOptions
      >
    ) -> Void,
  ) -> OpenAIChatCompletionsModel {
    var configuration = CompatibleModelConfiguration(
      options: defaultOptions,
      compatible: defaultCompatible,
    )
    configure(&configuration)
    return OpenAIChatCompletionsModel(
      id: id,
      endpoint: openAIExecutionEndpoint(),
      support: support,
      options: configuration.options,
      tokenUsageObserver: configuration.tokenUsageObserver,
      wireExtension: AnyOpenAICompatibleExtension(
        GenericChatCompatibleExtension(
          options: configuration.compatible,
          interruptedFinishReasons: interruptedFinishReasons,
        )
      ),
      responseMetadataObserver: nil,
    )
  }
}

extension RemoteEndpoint where API == OpenAIAPI {
  /// Creates an `OpenAIChatCompletionsModel` configured with explicit third-party gateway wire variations.
  ///
  /// The `configure` closure receives a ``CompatibleModelConfiguration`` seeded with
  /// `OpenAIChatCompletionsModel.Options.default` (forwarded via `@dynamicMemberLookup`) and
  /// `OpenAIChatCompletionsModel.CompatibleOptions.default` under `compatible`.
  public func compatibleChatModel(
    id: String,
    support: ModelSupport = .openAIChatCompletions,
    configure: (
      inout CompatibleModelConfiguration<
        OpenAIChatCompletionsModel.Options, OpenAIChatCompletionsModel.CompatibleOptions
      >
    ) -> Void = { _ in },
  ) -> OpenAIChatCompletionsModel {
    makeCompatibleChatModel(
      id: id,
      support: support,
      configure: configure,
    )
  }
}

private enum CompatibleReplayMetadata {
  static let reasoningContent = "rfm.reasoning_content"
  static let reasoningText = "rfm.reasoning_text"
  static let taggedReasoningVerbatim = "rfm.tagged_reasoning_verbatim"
  static let googleThoughtSignature = "rfm.google_thought_signature"
}

struct GenericChatCompatibleExtension: OpenAICompatibleExtension {
  let options: OpenAIChatCompletionsModel.CompatibleOptions
  let interruptedFinishReasons: Set<String>

  init(
    options: OpenAIChatCompletionsModel.CompatibleOptions,
    interruptedFinishReasons: Set<String> = [],
  ) {
    self.options = options
    self.interruptedFinishReasons = interruptedFinishReasons
  }

  func effectiveReasoningScope(base: ReasoningReplayScope?) -> ReasoningReplayScope? {
    options.reasoningReplay.scope
  }

  func schemaPolicy(for base: OpenAISchemaPolicy) -> OpenAISchemaPolicy {
    options.schema.apply(to: base)
  }

  func prepareRequest(_ body: inout JSONObject) throws {
    if options.usesLegacyMaxTokens, let maxTokens = body.removeValue(forKey: "max_completion_tokens") {
      body["max_tokens"] = maxTokens
    }
    if !options.includesStreamUsage {
      body.removeValue(forKey: "stream_options")
    }
  }

  func makeStreamExtension(wireProtocol: OpenAIWireProtocol) -> (any OpenAIStreamExtension)? {
    guard wireProtocol == .chatCompletions else { return nil }
    return GenericChatStreamExtension(
      extractsTaggedReasoning: options.extractsTaggedReasoning,
      interruptedFinishReasons: interruptedFinishReasons,
    )
  }

  func encodeReplay(
    _ payload: inout OpenAIReplayPayload,
    context: OpenAIReplayContext,
  ) {
    guard context.wireProtocol == .chatCompletions,
      var msg = payload.chatAssistantMessage,
      let dialect = options.reasoningReplay.dialect
    else {
      return
    }

    var reasoningContentParts: [String] = []
    var reasoningTextParts: [String] = []
    var taggedVerbatimParts: [String] = []
    var messageThoughtSignature: String?
    var detectedDialect: OpenAIChatCompletionsModel.CompatibleOptions.ReasoningDialect?

    for entry in context.sameOriginReasonings {
      if let rc = entry.metadata[CompatibleReplayMetadata.reasoningContent], !rc.isEmpty {
        reasoningContentParts.append(rc)
        detectedDialect = detectedDialect ?? .reasoningContent
      }
      if let rt = entry.metadata[CompatibleReplayMetadata.reasoningText], !rt.isEmpty {
        reasoningTextParts.append(rt)
        detectedDialect = detectedDialect ?? .reasoning
      }
      if let verbatim = entry.metadata[CompatibleReplayMetadata.taggedReasoningVerbatim], !verbatim.isEmpty {
        taggedVerbatimParts.append(verbatim)
      }
      if let sig = entry.metadata[CompatibleReplayMetadata.googleThoughtSignature], !sig.isEmpty {
        messageThoughtSignature = sig
        detectedDialect = detectedDialect ?? .googleThoughtSignature
      } else if let sigData = entry.signature,
        let sigStr = String(data: sigData, encoding: .utf8),
        !sigStr.isEmpty
      {
        messageThoughtSignature = sigStr
        detectedDialect = detectedDialect ?? .googleThoughtSignature
      }
    }

    let effectiveDialect = dialect == .auto ? detectedDialect : dialect

    if dialect == .auto, !taggedVerbatimParts.isEmpty {
      payload.chatContentPrefix = taggedVerbatimParts.joined(separator: "\n")
      payload.hasReplayedReasoning = true
    }

    switch effectiveDialect {
    case nil, .auto, .googleThoughtSignature:
      break
    case .reasoningContent:
      let combined =
        !reasoningContentParts.isEmpty
        ? reasoningContentParts.joined(separator: "\n")
        : reasoningTextParts.joined(separator: "\n")
      if !combined.isEmpty {
        msg["reasoning_content"] = .string(combined)
        payload.hasReplayedReasoning = true
      }
    case .reasoning:
      let combined =
        !reasoningTextParts.isEmpty
        ? reasoningTextParts.joined(separator: "\n")
        : reasoningContentParts.joined(separator: "\n")
      if !combined.isEmpty {
        msg["reasoning"] = .string(combined)
        payload.hasReplayedReasoning = true
      }
    }

    let replaysSignatures = context.allowsReasoningReplay && (dialect == .googleThoughtSignature || dialect == .auto)
    if replaysSignatures, context.toolCalls.isEmpty, let sig = messageThoughtSignature, !sig.isEmpty {
      msg["extra_content"] = ["google": ["thought_signature": .string(sig)]]
      payload.hasReplayedReasoning = true
    }

    if replaysSignatures, !context.toolCalls.isEmpty, var encodedCalls = msg["tool_calls"]?.arrayValue {
      for call in context.toolCalls where encodedCalls.indices.contains(call.index) {
        guard var callObj = encodedCalls[call.index].objectValue else { continue }
        let callSig = call.isSameOrigin ? call.metadata[CompatibleReplayMetadata.googleThoughtSignature] : nil
        if let sig = callSig ?? (call.index == 0 ? messageThoughtSignature : nil), !sig.isEmpty {
          callObj["extra_content"] = ["google": ["thought_signature": .string(sig)]]
          encodedCalls[call.index] = .object(callObj)
        } else if dialect == .googleThoughtSignature && call.index == 0 {
          callObj["extra_content"] = ["google": ["thought_signature": "skip_thought_signature_validator"]]
          encodedCalls[call.index] = .object(callObj)
        }
      }
      msg["tool_calls"] = .array(encodedCalls)
    }

    payload.chatAssistantMessage = msg
  }
}

struct GenericChatStreamExtension: OpenAIStreamExtension {
  private let extractsTaggedReasoning: Bool
  private let interruptedFinishReasons: Set<String>
  private var taggedSplitter: CompatibleTaggedReasoningSplitter
  private var reasoningContentText = ""
  private var genericReasoningText = ""
  private var messageThoughtSignature: String?
  private var toolCallSignatures: [OpenAIToolCallSlot: String] = [:]
  private var interruptedReason: String?

  init(extractsTaggedReasoning: Bool, interruptedFinishReasons: Set<String> = []) {
    self.extractsTaggedReasoning = extractsTaggedReasoning
    self.interruptedFinishReasons = interruptedFinishReasons
    self.taggedSplitter = CompatibleTaggedReasoningSplitter(enabled: extractsTaggedReasoning)
  }

  mutating func ingest(
    payload: JSONObject,
    streaming: Bool,
    toolCalls: [OpenAIStreamToolCallDelta],
  ) -> OpenAIStreamExtensionUpdate {
    let choice = payload["choices"]?.arrayValue?.first?.objectValue
    if let reason = choice?["finish_reason"]?.stringValue?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased(),
      interruptedFinishReasons.contains(reason)
    {
      interruptedReason = reason
      return OpenAIStreamExtensionUpdate(interruptedReason: reason)
    }

    for callDelta in toolCalls {
      if let sig = callDelta.rawObject["extra_content"]?["google"]?["thought_signature"]?.stringValue, !sig.isEmpty {
        toolCallSignatures[callDelta.slot] = sig
      }
    }

    let delta = streaming ? choice?["delta"]?.objectValue : nil
    guard let message = delta ?? choice?["message"]?.objectValue else {
      return OpenAIStreamExtensionUpdate()
    }

    var deltas: [OpenAIExtensionStreamDelta] = []
    let contentReasoning = message["reasoning_content"]?.stringValue ?? ""
    let reasoning = message["reasoning"]?.stringValue ?? ""

    if !contentReasoning.isEmpty || !reasoning.isEmpty {
      let prefix = taggedSplitter.preferStructuredReasoning()
      if !prefix.isEmpty {
        deltas.append(.text(prefix))
      }
    }
    if !contentReasoning.isEmpty {
      reasoningContentText += contentReasoning
      deltas.append(.reasoning(contentReasoning))
    }
    if !reasoning.isEmpty {
      genericReasoningText += reasoning
      if contentReasoning.isEmpty {
        deltas.append(.reasoning(reasoning))
      }
    }

    if let sig = message["extra_content"]?["google"]?["thought_signature"]?.stringValue, !sig.isEmpty {
      messageThoughtSignature = sig
    }

    if extractsTaggedReasoning {
      if let content = message["content"]?.stringValue, !content.isEmpty {
        let split = taggedSplitter.feed(content)
        if !split.reasoningDelta.isEmpty {
          deltas.append(.reasoning(split.reasoningDelta))
        }
        if !split.answerDelta.isEmpty {
          deltas.append(.text(split.answerDelta))
        }
      }
      return OpenAIStreamExtensionUpdate(deltas: deltas, handledMessageContent: true)
    }

    return OpenAIStreamExtensionUpdate(deltas: deltas, handledMessageContent: false)
  }

  mutating func finish() -> [OpenAIExtensionStreamDelta] {
    guard extractsTaggedReasoning else { return [] }
    let split = taggedSplitter.finish()
    var deltas: [OpenAIExtensionStreamDelta] = []
    if !split.reasoningDelta.isEmpty {
      deltas.append(.reasoning(split.reasoningDelta))
    }
    if !split.answerDelta.isEmpty {
      deltas.append(.text(split.answerDelta))
    }
    return deltas
  }

  func finalize() -> OpenAIExtensionTurnResult {
    var reasoningMeta: [String: String] = [:]
    if !reasoningContentText.isEmpty {
      reasoningMeta[CompatibleReplayMetadata.reasoningContent] = reasoningContentText
    }
    if !genericReasoningText.isEmpty {
      reasoningMeta[CompatibleReplayMetadata.reasoningText] = genericReasoningText
    }
    let verbatim = taggedSplitter.capturedVerbatimBlock
    if !verbatim.isEmpty {
      reasoningMeta[CompatibleReplayMetadata.taggedReasoningVerbatim] = verbatim
    }
    if let sig = messageThoughtSignature, !sig.isEmpty {
      reasoningMeta[CompatibleReplayMetadata.googleThoughtSignature] = sig
    }

    var toolCallMeta: [OpenAIToolCallSlot: [String: String]] = [:]
    for (slot, sig) in toolCallSignatures where !sig.isEmpty {
      toolCallMeta[slot] = [CompatibleReplayMetadata.googleThoughtSignature: sig]
    }

    return OpenAIExtensionTurnResult(
      reasoningSignature: messageThoughtSignature.flatMap { $0.isEmpty ? nil : Data($0.utf8) },
      reasoningReplayMetadata: reasoningMeta,
      toolCallReplayMetadata: toolCallMeta,
      interruptedReason: interruptedReason,
    )
  }
}
