import Foundation
public import RemoteFoundationModelsCore
public import RemoteFoundationModelsOpenAI

extension OpenAIChatCompletionsModel {
  /// OpenRouter options attached to this model, or `nil` for official or non-OpenRouter instances.
  public var openRouterOptions: OpenRouter.Options? {
    compatibleExtension(as: OpenRouterExtension.self)?.options
  }
}

extension OpenAIResponsesModel {
  /// OpenRouter options attached to this model, or `nil` for official or non-OpenRouter instances.
  public var openRouterOptions: OpenRouter.Options? {
    compatibleExtension(as: OpenRouterExtension.self)?.options
  }
}

extension RemoteEndpoint where API == OpenRouterAPI {
  /// Creates an `OpenAIChatCompletionsModel` configured with OpenRouter routing and fallback options.
  ///
  /// The `configure` closure receives an ``OpenRouter/ModelConfiguration`` seeded with
  /// `OpenAIChatCompletionsModel.Options.default` (forwarded via `@dynamicMemberLookup`) and
  /// ``OpenRouter/Options/default`` under `openRouter`.
  public func chatModel(
    id: String,
    support: ModelSupport = .openAIChatCompletions,
    configure: (inout OpenRouter.ModelConfiguration<OpenAIChatCompletionsModel.Options>) -> Void = { _ in },
  ) -> OpenAIChatCompletionsModel {
    var configuration = OpenRouter.ModelConfiguration(options: OpenAIChatCompletionsModel.Options.default)
    configure(&configuration)
    return OpenAIChatCompletionsModel(
      id: id,
      endpoint: openAIExecutionEndpoint(),
      support: support,
      options: configuration.options,
      tokenUsageObserver: configuration.tokenUsageObserver,
      wireExtension: AnyOpenAICompatibleExtension(
        OpenRouterExtension(
          options: configuration.openRouter,
          isDynamicRouter: OpenRouter.Router.isDynamicRouter(id),
        )
      ),
      responseMetadataObserver: wrapOpenRouterMetadataObserver(configuration.responseMetadataObserver),
    )
  }

  /// Creates an `OpenAIResponsesModel` configured with OpenRouter routing and fallback options.
  ///
  /// The `configure` closure receives an ``OpenRouter/ModelConfiguration`` seeded with
  /// `OpenAIResponsesModel.Options.default` (forwarded via `@dynamicMemberLookup`) and
  /// ``OpenRouter/Options/default`` under `openRouter`. When `responseMetadataObserver` is set inside
  /// `configure`, the model attaches `X-OpenRouter-Metadata: enabled` on Responses inference requests
  /// unless the endpoint's `extraHeaders` already specifies `X-OpenRouter-Metadata` (leaving
  /// `listModels()` discovery requests unchanged).
  public func responsesModel(
    id: String,
    support: ModelSupport = .openAIResponses,
    hostedTools: [OpenAIResponsesModel.HostedTool] = [],
    configure: (inout OpenRouter.ModelConfiguration<OpenAIResponsesModel.Options>) -> Void = { _ in },
  ) -> OpenAIResponsesModel {
    var configuration = OpenRouter.ModelConfiguration(options: OpenAIResponsesModel.Options.default)
    configure(&configuration)
    return OpenAIResponsesModel(
      id: id,
      endpoint: openAIExecutionEndpoint(),
      support: support,
      hostedTools: hostedTools,
      options: configuration.options,
      tokenUsageObserver: configuration.tokenUsageObserver,
      wireExtension: AnyOpenAICompatibleExtension(
        OpenRouterExtension(
          options: configuration.openRouter,
          isDynamicRouter: OpenRouter.Router.isDynamicRouter(id),
        )
      ),
      responseMetadataObserver: wrapOpenRouterMetadataObserver(configuration.responseMetadataObserver),
      defaultInferenceHeaders: configuration.responseMetadataObserver != nil
        ? ["X-OpenRouter-Metadata": "enabled"] : [:],
    )
  }
}

private func wrapOpenRouterMetadataObserver(
  _ observer: OpenRouter.ResponseMetadataObserver?
) -> OpenAIResponseMetadataObserver? {
  guard let observer else { return nil }
  return { raw in
    if let metadata = raw as? OpenRouter.ResponseMetadata {
      observer(metadata)
    }
  }
}

private enum OpenRouterReplayMetadata {
  static let reasoningDetailsJSON = "rfm.reasoning_details_json"
  static let reasoningText = "rfm.reasoning_text"
  static let reasoningContent = "rfm.reasoning_content"
}

/// Independent `OpenAICompatibleExtension` conformance dedicated exclusively to OpenRouter.
struct OpenRouterExtension: OpenAICompatibleExtension {
  let options: OpenRouter.Options
  let isDynamicRouter: Bool

  private var suppressesOpaqueReasoningByDefault: Bool {
    options.hasCrossModelFallbacks || isDynamicRouter
  }

  func validateConfiguration(modelID: String) throws {
    try options.validate()
  }

  func canonicalOriginModelID(for modelID: String) -> String {
    OpenRouter.RoutingVariant.canonicalOriginModelID(for: modelID)
  }

  func effectiveReasoningScope(base: ReasoningReplayScope?) -> ReasoningReplayScope? {
    switch options.reasoningReplay {
    case .disabled:
      return nil
    case .replay(let scope):
      return scope
    case .automatic:
      if suppressesOpaqueReasoningByDefault {
        return nil
      }
      return base ?? .currentTurn
    }
  }

  func prepareRequest(_ body: inout JSONObject) throws {
    options.apply(to: &body)
  }

  func makeStreamExtension(wireProtocol: OpenAIWireProtocol) -> (any OpenAIStreamExtension)? {
    OpenRouterStreamExtension(wireProtocol: wireProtocol)
  }

  func encodeReplay(
    _ payload: inout OpenAIReplayPayload,
    context: OpenAIReplayContext,
  ) {
    let allowsReplay = context.allowsReasoningReplay && effectiveReasoningScope(base: .currentTurn) != nil

    switch context.wireProtocol {
    case .responses:
      if !allowsReplay {
        payload.responsesItems.removeAll { record in
          if case .reasoning = record.source { return true }
          return record.item["type"] == .string("reasoning")
        }
        return
      }
      // Preserve OpenRouter Responses reasoning items that carry a `signature` without `encrypted_content`.
      for entry in context.sameOriginReasonings {
        guard !entry.hasEncodedInCore,
          entry.signature?.isEmpty != false,
          let rawJSON = entry.metadata[OpenAIReplayMetadata.itemJSON],
          var itemObj = try? JSONObject.parse(rawJSON),
          itemObj["type"] == .string("reasoning"),
          let sig = itemObj["signature"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
          !sig.isEmpty
        else {
          continue
        }
        if itemObj["summary"]?.arrayValue == nil {
          itemObj["summary"] =
            entry.plainText.isEmpty
            ? .array([])
            : .array([.object(["type": .string("summary_text"), "text": .string(entry.plainText)])])
        }
        payload.responsesItems.append(
          OpenAIResponsesReplayRecord(
            wireOrder: entry.wireOrder,
            item: itemObj,
            source: entry.source,
          ))
      }

    case .chatCompletions:
      guard allowsReplay, var msg = payload.chatAssistantMessage else { return }

      var hasStructuredDetails = false
      var filteredDetails: [JSONValue] = []
      var reasoningTextParts: [String] = []
      var reasoningContentParts: [String] = []

      for entry in context.sameOriginReasonings {
        if let detailsJSON = entry.metadata[OpenRouterReplayMetadata.reasoningDetailsJSON],
          !detailsJSON.isEmpty,
          let parsed = try? JSONValue.parse(detailsJSON),
          case .array(let items) = parsed
        {
          hasStructuredDetails = true
          filteredDetails.append(contentsOf: OpenRouterReasoningDetailsMerger.filteredForReplay(items))
        }
        if let text = entry.metadata[OpenRouterReplayMetadata.reasoningText], !text.isEmpty {
          reasoningTextParts.append(text)
        }
        if let content = entry.metadata[OpenRouterReplayMetadata.reasoningContent], !content.isEmpty {
          reasoningContentParts.append(content)
        }
      }

      if hasStructuredDetails {
        if !filteredDetails.isEmpty {
          msg["reasoning_details"] = .array(filteredDetails)
          payload.hasReplayedReasoning = true
        }
      } else if !reasoningTextParts.isEmpty {
        msg["reasoning"] = .string(reasoningTextParts.joined(separator: "\n"))
        payload.hasReplayedReasoning = true
      } else if !reasoningContentParts.isEmpty {
        msg["reasoning_content"] = .string(reasoningContentParts.joined(separator: "\n"))
        payload.hasReplayedReasoning = true
      }

      payload.chatAssistantMessage = msg
    }
  }
}

/// Single-pass stream/unary extension decoder for OpenRouter Chat Completions and Responses.
struct OpenRouterStreamExtension: OpenAIStreamExtension {
  private let wireProtocol: OpenAIWireProtocol
  private var billedCost: Double?
  private var provider: String?
  private var servedModelID: String?
  private var reasoningDetailsMerger = OpenRouterReasoningDetailsMerger()
  private var reasoningText = ""
  private var reasoningContentText = ""

  init(wireProtocol: OpenAIWireProtocol) {
    self.wireProtocol = wireProtocol
  }

  mutating func ingest(
    payload: JSONObject,
    streaming: Bool,
    toolCalls: [OpenAIStreamToolCallDelta],
  ) -> OpenAIStreamExtensionUpdate {
    let responseObject = wireProtocol == .responses ? payload["response"]?.objectValue : nil
    if let model = Self.trimmedNonEmpty(responseObject?["model"]) ?? Self.trimmedNonEmpty(payload["model"]) {
      servedModelID = model
    }
    if let resolvedProvider = Self.extractProvider(from: payload, response: responseObject) {
      provider = resolvedProvider
    }
    if let usageObj = responseObject?["usage"]?.objectValue ?? payload["usage"]?.objectValue,
      let cost = usageObj["cost"]?.doubleValue,
      cost.isFinite
    {
      billedCost = cost == 0 ? 0.0 : cost
    }

    guard wireProtocol == .chatCompletions else {
      return OpenAIStreamExtensionUpdate()
    }

    let choice = payload["choices"]?.arrayValue?.first?.objectValue
    let delta = streaming ? choice?["delta"]?.objectValue : nil
    guard let message = delta ?? choice?["message"]?.objectValue else {
      return OpenAIStreamExtensionUpdate()
    }

    var deltas: [OpenAIExtensionStreamDelta] = []
    let contentReasoning = message["reasoning_content"]?.stringValue ?? ""
    let reasoning = message["reasoning"]?.stringValue ?? ""
    let details = message["reasoning_details"]?.arrayValue ?? []

    if !contentReasoning.isEmpty {
      if reasoningDetailsMerger.isEmpty && details.isEmpty {
        reasoningContentText += contentReasoning
      }
      deltas.append(.reasoning(contentReasoning))
    }
    if !reasoning.isEmpty {
      if reasoningDetailsMerger.isEmpty && details.isEmpty {
        reasoningText += reasoning
      }
      if contentReasoning.isEmpty {
        deltas.append(.reasoning(reasoning))
      }
    }
    if !details.isEmpty {
      reasoningDetailsMerger.ingest(details)
      reasoningText = ""
      reasoningContentText = ""
      if contentReasoning.isEmpty && reasoning.isEmpty {
        for item in details {
          let primary = item["text"]?.stringValue
          let text = (primary?.isEmpty == false ? primary : nil) ?? item["summary"]?.stringValue
          if let text, !text.isEmpty {
            deltas.append(.reasoning(text))
          }
        }
      }
    }

    return OpenAIStreamExtensionUpdate(deltas: deltas, handledMessageContent: false)
  }

  func finalize() -> OpenAIExtensionTurnResult {
    var reasoningMeta: [String: String] = [:]
    if !reasoningDetailsMerger.isEmpty {
      reasoningMeta[OpenRouterReplayMetadata.reasoningDetailsJSON] =
        JSONValue.array(reasoningDetailsMerger.mergedArray()).encodedString()
    } else if !reasoningText.isEmpty {
      reasoningMeta[OpenRouterReplayMetadata.reasoningText] = reasoningText
    } else if !reasoningContentText.isEmpty {
      reasoningMeta[OpenRouterReplayMetadata.reasoningContent] = reasoningContentText
    }
    let metadata = OpenRouter.ResponseMetadata(
      billedCost: billedCost,
      provider: provider,
      servedModelID: servedModelID,
    )
    return OpenAIExtensionTurnResult(
      servedModelID: servedModelID,
      reasoningReplayMetadata: reasoningMeta,
      responseMetadata: metadata.isEmpty ? nil : metadata,
    )
  }

  private static func extractProvider(from payload: JSONObject, response: JSONObject?) -> String? {
    if let direct = trimmedNonEmpty(response?["provider"]) ?? trimmedNonEmpty(payload["provider"]) {
      return direct
    }
    guard
      let routerMetadata =
        response?["openrouter_metadata"]?.objectValue
        ?? payload["openrouter_metadata"]?.objectValue
    else {
      return nil
    }
    if let available = routerMetadata["endpoints"]?["available"]?.arrayValue {
      for entry in available where entry["selected"]?.boolValue == true {
        if let name = trimmedNonEmpty(entry["provider"]) ?? trimmedNonEmpty(entry["provider_name"]) {
          return name
        }
      }
    }
    if let attempts = routerMetadata["attempts"]?.arrayValue {
      for attempt in attempts.reversed() {
        let hasError = RemoteHTTPClient.isNonEmptyErrorValue(attempt["error"])
        let failedStatus = attempt["status"]?.intValue.map { !(200...299).contains($0) } ?? false
        if !hasError, !failedStatus, let name = trimmedNonEmpty(attempt["provider"]) {
          return name
        }
      }
      for attempt in attempts.reversed() {
        if let name = trimmedNonEmpty(attempt["provider"]) {
          return name
        }
      }
    }
    return nil
  }

  private static func trimmedNonEmpty(_ value: JSONValue?) -> String? {
    guard let raw = value?.stringValue else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}
