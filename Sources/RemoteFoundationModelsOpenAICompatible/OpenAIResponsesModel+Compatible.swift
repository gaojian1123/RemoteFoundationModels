public import RemoteFoundationModelsCore
public import RemoteFoundationModelsOpenAI

extension OpenAIResponsesModel {
  /// Explicit wire variations for third-party OpenAI-compatible Responses gateways.
  public struct CompatibleOptions: Sendable, Hashable {
    /// Explicitly request `reasoning.encrypted_content` in `include` on each Responses request.
    ///
    /// Enable for stateless gateways (such as Meta's Responses endpoint) that require the selector
    /// to return encrypted reasoning items. Defaults to `false`.
    public var requestsEncryptedReasoning: Bool
    /// Replay same-origin unsigned `reasoning` items carrying `reasoning_text` content parts.
    ///
    /// Enable for Responses gateways (such as DeepSeek Responses thinking mode) that emit plain
    /// `reasoning_text` items without `encrypted_content` and require them on follow-up tool turns.
    /// Defaults to `false`.
    public var replaysUnsignedReasoningText: Bool
    /// Wire schema constraint encoding and non-object root wrapping policy.
    public var schema: OpenAICompatibleSchemaOptions

    /// Default generic Responses gateway options.
    public static let `default` = Self()

    /// Creates explicit wire variations for a Responses gateway without runtime probing.
    public init(
      requestsEncryptedReasoning: Bool = false,
      replaysUnsignedReasoningText: Bool = false,
      schema: OpenAICompatibleSchemaOptions = .default,
    ) {
      self.requestsEncryptedReasoning = requestsEncryptedReasoning
      self.replaysUnsignedReasoningText = replaysUnsignedReasoningText
      self.schema = schema
    }
  }

  /// Generic gateway options attached to this model, or `nil` for official or OpenRouter instances.
  public var compatibleOptions: CompatibleOptions? {
    compatibleExtension(as: GenericResponsesCompatibleExtension.self)?.options
  }
}

extension RemoteEndpoint where API: OpenAICompatibleAPI {
  func makeCompatibleResponsesModel(
    id: String,
    support: ModelSupport,
    hostedTools: [OpenAIResponsesModel.HostedTool],
    defaultOptions: OpenAIResponsesModel.Options = .default,
    defaultCompatible: OpenAIResponsesModel.CompatibleOptions = .default,
    configure: (
      inout CompatibleModelConfiguration<
        OpenAIResponsesModel.Options, OpenAIResponsesModel.CompatibleOptions
      >
    ) -> Void,
  ) -> OpenAIResponsesModel {
    var configuration = CompatibleModelConfiguration(
      options: defaultOptions,
      compatible: defaultCompatible,
    )
    configure(&configuration)
    return OpenAIResponsesModel(
      id: id,
      endpoint: openAIExecutionEndpoint(),
      support: support,
      hostedTools: hostedTools,
      options: configuration.options,
      tokenUsageObserver: configuration.tokenUsageObserver,
      wireExtension: AnyOpenAICompatibleExtension(
        GenericResponsesCompatibleExtension(options: configuration.compatible)
      ),
      responseMetadataObserver: nil,
    )
  }
}

extension RemoteEndpoint where API == OpenAICompatible {
  /// Creates an `OpenAIResponsesModel` configured with explicit third-party gateway wire variations.
  ///
  /// The `configure` closure receives a ``CompatibleModelConfiguration`` seeded with
  /// ``OpenAIResponsesModel/Options/default`` (forwarded via `@dynamicMemberLookup`) and
  /// ``OpenAIResponsesModel/CompatibleOptions/default`` under `compatible`.
  public func compatibleResponsesModel(
    id: String,
    support: ModelSupport = .openAIResponses,
    hostedTools: [OpenAIResponsesModel.HostedTool] = [],
    configure: (
      inout CompatibleModelConfiguration<
        OpenAIResponsesModel.Options, OpenAIResponsesModel.CompatibleOptions
      >
    ) -> Void = { _ in },
  ) -> OpenAIResponsesModel {
    makeCompatibleResponsesModel(
      id: id,
      support: support,
      hostedTools: hostedTools,
      configure: configure,
    )
  }
}

struct GenericResponsesCompatibleExtension: OpenAICompatibleExtension {
  let options: OpenAIResponsesModel.CompatibleOptions

  func schemaPolicy(for base: OpenAISchemaPolicy) -> OpenAISchemaPolicy {
    options.schema.apply(to: base)
  }

  func prepareRequest(_ body: inout JSONObject) throws {
    guard options.requestsEncryptedReasoning else { return }
    let selector = JSONValue.string("reasoning.encrypted_content")
    var include = body["include"]?.arrayValue ?? []
    if !include.contains(selector) {
      include.append(selector)
    }
    body["include"] = .array(include)
  }

  func encodeReplay(
    _ payload: inout OpenAIReplayPayload,
    context: OpenAIReplayContext,
  ) {
    guard options.replaysUnsignedReasoningText,
      context.wireProtocol == .responses,
      context.allowsReasoningReplay
    else {
      return
    }
    for entry in context.sameOriginReasonings {
      guard !entry.hasEncodedInCore, entry.signature?.isEmpty != false else { continue }
      let parsedItem = entry.metadata[OpenAIReplayMetadata.itemJSON].flatMap { try? JSONObject.parse($0) }
      if var itemObj = parsedItem,
        itemObj["type"] == .string("reasoning"),
        let content = itemObj["content"]?.arrayValue,
        !content.isEmpty
      {
        itemObj.removeValue(forKey: "summary")
        itemObj.removeValue(forKey: "encrypted_content")
        payload.responsesItems.append(
          OpenAIResponsesReplayRecord(wireOrder: entry.wireOrder, item: itemObj, source: entry.source)
        )
      } else if !entry.plainText.isEmpty {
        var itemObj: JSONObject = [
          "type": .string("reasoning"),
          "content": .array([
            .object(["type": .string("reasoning_text"), "text": .string(entry.plainText)])
          ]),
        ]
        if let id = parsedItem?["id"]?.stringValue, !id.isEmpty {
          itemObj["id"] = .string(id)
        }
        payload.responsesItems.append(
          OpenAIResponsesReplayRecord(wireOrder: entry.wireOrder, item: itemObj, source: entry.source)
        )
      }
    }
  }
}
