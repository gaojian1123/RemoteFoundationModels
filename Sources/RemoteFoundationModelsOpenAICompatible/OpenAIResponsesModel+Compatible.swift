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
    /// Wire schema constraint encoding and non-object root wrapping policy.
    public var schema: OpenAICompatibleSchemaOptions

    /// Default generic Responses gateway options.
    public static let `default` = Self()

    /// Creates explicit wire variations for a Responses gateway without runtime probing.
    public init(
      requestsEncryptedReasoning: Bool = false,
      schema: OpenAICompatibleSchemaOptions = .default,
    ) {
      self.requestsEncryptedReasoning = requestsEncryptedReasoning
      self.schema = schema
    }
  }

  /// Generic gateway options attached to this model, or `nil` for official or non-generic instances.
  public var compatibleOptions: CompatibleOptions? {
    compatibleExtension(as: GenericResponsesCompatibleExtension.self)?.options
  }

  /// Creates an `OpenAIResponsesModel` configured with explicit third-party gateway wire variations.
  public static func compatible(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = .default,
    compatible: CompatibleOptions = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIResponsesModel {
    OpenAIResponsesModel(
      id: id,
      endpoint: endpoint,
      support: support,
      hostedTools: hostedTools,
      options: options,
      tokenUsageObserver: tokenUsageObserver,
      wireExtension: AnyOpenAICompatibleExtension(GenericResponsesCompatibleExtension(options: compatible)),
      responseMetadataObserver: nil,
    )
  }
}

struct GenericResponsesCompatibleExtension: OpenAICompatibleExtension {
  let options: OpenAIResponsesModel.CompatibleOptions

  func schemaPolicy(for base: OpenAISchemaPolicy) -> OpenAISchemaPolicy {
    options.schema.apply(to: base)
  }

  func prepareRequest(
    _ body: inout JSONObject,
    context: OpenAIRequestPreparationContext,
  ) throws {
    guard options.requestsEncryptedReasoning else { return }
    let selector = JSONValue.string("reasoning.encrypted_content")
    var include = body["include"]?.arrayValue ?? []
    if !include.contains(selector) {
      include.append(selector)
    }
    body["include"] = .array(include)
  }
}
