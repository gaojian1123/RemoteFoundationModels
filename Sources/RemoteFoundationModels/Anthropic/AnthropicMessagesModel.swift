public import Foundation
public import FoundationModels
import os
#if canImport(FoundationModels, _version: 2.1.14)
  public import UniformTypeIdentifiers
#endif

/// Value-only settings for the Anthropic Messages protocol.
public struct AnthropicMessagesOptions: Hashable, Sendable, Codable {
  /// Explicit controls that override the model's default thinking behavior.
  public enum Thinking: Hashable, Sendable, Codable {
    /// Controls the visibility of thinking text, not whether signatures are preserved.
    public enum Display: String, Hashable, Sendable, Codable {
      /// Return a summary together with its signature.
      case summarized
      /// Return signatures without visible thinking text.
      case omitted
    }

    /// Let the model decide when to think.
    case adaptive(display: Display? = nil)
    /// Request no thinking on models that allow it.
    case disabled
  }

  /// Opt-in ephemeral prompt caching that may incur additional write charges.
  public enum PromptCaching: Hashable, Sendable, Codable {
    /// Lifetime of a cached prefix.
    public enum TTL: String, Sendable, Hashable, Codable {
      /// Five-minute cache lifetime.
      case fiveMinutes = "5m"
      /// One-hour cache lifetime.
      case oneHour = "1h"
    }

    /// Cache up to the last cacheable block of each request.
    case automatic(ttl: TTL = .fiveMinutes)
    /// Cache only up to the end of the system instructions, if present.
    case systemPrefix(ttl: TTL = .fiveMinutes)
  }

  /// Explicit `anthropic-version` request header.
  public var apiVersion: AnthropicAPIVersion
  /// Output limit when no per-generation limit was supplied.
  public var defaultMaxTokens: Int
  /// Explicit thinking behavior, separate from per-request reasoning effort.
  public var thinking: Thinking?
  /// Optional prompt cache breakpoint and lifetime.
  public var promptCaching: PromptCaching?
  /// Whether to send earlier user turns' same-origin reasoning blocks.
  public var replaysPriorTurnReasoning: Bool
  /// Allow one portable schema retry after a constraint rejection.
  public var allowsPortableSchemaFallback: Bool
  /// Adaptive mode permits dropping an explicitly rejected tool `strict` flag.
  public var compatibilityPolicy: CompatibilityPolicy
  /// Encoding policy for image attachments.
  public var imageEncoding: ImageEncoding
  /// Inline PDF policy for user prompts, disabled by default.
  public var pdfAttachments: PDFAttachmentOptions?
  /// Transient retries before committing output.
  public var retryPolicy: RetryPolicy
  /// Timeout for each HTTP request.
  public var requestTimeout: Duration
  /// Maximum interval between SSE events.
  public var sseIdleTimeout: Duration

  /// Creates options without enabling thinking overrides or prompt caching by default.
  public init(
    apiVersion: AnthropicAPIVersion = .default,
    defaultMaxTokens: Int = 4096,
    thinking: Thinking? = nil,
    promptCaching: PromptCaching? = nil,
    replaysPriorTurnReasoning: Bool = false,
    allowsPortableSchemaFallback: Bool = true,
    compatibilityPolicy: CompatibilityPolicy = .strict,
    imageEncoding: ImageEncoding = .default,
    pdfAttachments: PDFAttachmentOptions? = nil,
    retryPolicy: RetryPolicy = .default,
    requestTimeout: Duration = .seconds(120),
    sseIdleTimeout: Duration = .seconds(60),
  ) {
    self.apiVersion = apiVersion
    self.defaultMaxTokens = defaultMaxTokens
    self.thinking = thinking
    self.promptCaching = promptCaching
    self.replaysPriorTurnReasoning = replaysPriorTurnReasoning
    self.allowsPortableSchemaFallback = allowsPortableSchemaFallback
    self.compatibilityPolicy = compatibilityPolicy
    self.imageEncoding = imageEncoding
    self.pdfAttachments = pdfAttachments
    self.retryPolicy = retryPolicy
    self.requestTimeout = requestTimeout
    self.sseIdleTimeout = sseIdleTimeout
  }
}

/// Stateless `LanguageModel` for Anthropic Messages and compatible gateways.
public struct AnthropicMessagesModel: LanguageModel, Sendable {
  /// Native Anthropic API root.
  public static let defaultBaseURL: URL = {
    guard let url = URL(string: "https://api.anthropic.com") else {
      preconditionFailure("Invalid default Anthropic URL.")
    }
    return url
  }()

  /// Executes a single Messages turn, including pre-output compatibility retries.
  public struct Executor: LanguageModelExecutor, Sendable {
    /// Model served by this executor.
    public typealias Model = AnthropicMessagesModel

    /// Value-only executor identity, excluding transport, credentials and observers.
    public struct Configuration: Sendable, Hashable {
      /// Native or gateway API root.
      public var baseURL: URL
      /// Provider model identifier.
      public var modelID: String
      /// Messages wire and execution options.
      public var options: AnthropicMessagesOptions

      /// Creates a configuration without credentials.
      public init(baseURL: URL = Model.defaultBaseURL, modelID: String, options: AnthropicMessagesOptions = .init()) {
        self.baseURL = baseURL
        self.modelID = modelID
        self.options = options
      }
    }

    /// Validated configuration shared by matching models.
    public let configuration: Configuration

    /// Validates the endpoint and model identifier.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(baseURL: configuration.baseURL, modelID: configuration.modelID)
      self.configuration = configuration
    }

    /// Translates an Apple generation request to Messages, streaming results to the channel.
    public nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest, model: Model,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      try Task.checkCancellation()
      let options = configuration.options
      let endpoint = try EndpointURLResolver.resolveInference(
        baseURL: configuration.baseURL, target: .anthropicMessages, modelID: configuration.modelID,
      )
      let bridged = try BridgedGenerationRequest(
        request, imageEncoding: options.imageEncoding,
        pdfAttachments: model.capabilities.contains(.vision) ? options.pdfAttachments : nil,
        replaysPriorTurnReasoning: options.replaysPriorTurnReasoning,
      )
      let schemas = try PreparedTurnSchemas(schema: bridged.schema, tools: bridged.options.effectiveTools)
      let encoder = AnthropicRequestEncoder(schemas: schemas, transcript: request.transcript)
      let baseBody = try encoder.encode(bridged, configuration: configuration, origin: endpoint.canonicalOrigin)
      let auth = try await model.authentication.resolvedHeaders(style: .anthropicAPIKey)
      let headers = try options.apiVersion.headers(extra: model.extraHeaders, authentication: auth, streaming: true)
      let client = RemoteHTTPClient(
        transport: model.transport, retryPolicy: options.retryPolicy,
        outboundRequestObserver: model.outboundRequestObserver,
      )
      let sink = GenerationChannelSink(channel: channel)
      var portable = false
      var strictTools = schemas.hasTools && model.strictTools.withLock { $0 }
      var body = encoder.applyingSchemas(to: baseBody, portable: portable, strictTools: strictTools)
      while true {
        try Task.checkCancellation()
        let httpRequest = HTTPRequest(
          method: "POST", url: endpoint.url, headers: headers, body: body.encodedData(),
          timeout: options.requestTimeout,
          sensitiveHeaderNames: auth.sensitiveHeaderNames,
        )
        do {
          try await client.stream(
            httpRequest, sseIdleTimeout: options.sseIdleTimeout, hasImageAttachments: bridged.hasImageAttachments,
            hasPDFAttachments: bridged.hasPDFAttachments,
          ) { delivery, attempt in
            try await sink.withCommitObserver({ attempt.markCommitted() }) {
              let translator = AnthropicStreamTranslator(
                sink: sink, origin: endpoint.canonicalOrigin, schemas: schemas,
                usageObserver: model.tokenUsageObserver,
              )
              try await translator.process(delivery, attempt: attempt)
            }
          }
          return
        } catch let failure as RemoteHTTPFailure {
          guard failure.statusCode == 400, !failure.hadCommittedOutput, !sink.hasCommittedOutput,
            case .remote(.httpError) = failure.classification
          else { throw failure.toFoundationModelsError() }
          if strictTools, let rejection = Self.toolStrictRejection(failure.message) {
            guard options.compatibilityPolicy == .adaptive else { throw failure.toFoundationModelsError() }
            strictTools = false
            let changed =
              rejection == .request
              || model.strictTools.withLock { enabled in
                let previous = enabled
                enabled = false
                return previous
              }
            if changed { model.compatibilityEventObserver?(.downgradedToolSchemaToNonStrict(reason: failure.message)) }
            body = encoder.applyingSchemas(to: baseBody, portable: portable, strictTools: false)
          } else if !portable, options.allowsPortableSchemaFallback,
            PreparedGenerationSchema.classifyRejection(
              statusCode: 400, message: failure.message, providerCode: failure.providerCode,
              requiresExplicitConstraint: true,
            ) == .constraintUnsupported
          {
            let next = encoder.applyingSchemas(to: baseBody, portable: true, strictTools: strictTools)
            guard next != body else { throw failure.toFoundationModelsError() }
            body = next
            portable = true
            model.compatibilityEventObserver?(.downgradedStructuredOutputToPortableSchema(reason: failure.message))
          } else {
            throw failure.toFoundationModelsError()
          }
        }
      }
    }

    private enum RejectionScope { case request, model }

    private static func toolStrictRejection(_ message: String) -> RejectionScope? {
      let text = message.lowercased()
      // A rejected constraint may mention strict as a condition, not the offending field.
      guard let field = text.firstMatch(of: /\btools(?:\[\d*\]|\.\d+)?(?:\.custom)?\.strict\b/) else { return nil }
      let before = text[..<field.range.lowerBound]
      let after = text[field.range.upperBound...]
      let prefix = /\b(?:unknown|unrecognized|unsupported)(?:\s+(?:parameter|field|key))?[:\s'"`]*$/
      let suffix =
        /^[\s:'"`]*(?:is\s+)?(?:unsupported|unknown|unrecognized|not (?:supported|permitted|allowed)|extra inputs are not permitted)\b/
      guard before.contains(prefix) || after.contains(suffix) else { return nil }
      // Cache only an unqualified rejection. A combination of options may be unsupported.
      let remaining = before.replacing(prefix, with: "") + after.replacing(suffix, with: "")
      return remaining.contains(/[a-z0-9]/) ? .request : .model
    }
  }

  /// Non-secret executor identity.
  public let executorConfiguration: Executor.Configuration
  /// Capabilities advertised to the session.
  public let capabilities: LanguageModelCapabilities
  /// Credentials resolved separately for each generation.
  public let authentication: RemoteAuthentication
  /// Transport for streamed Messages requests.
  public let transport: any HTTPTransport
  /// Additional non-credential headers for the gateway.
  public let extraHeaders: [String: String]
  /// Observes requests after authentication headers have been stripped.
  public let outboundRequestObserver: OutboundRequestObserver?
  /// Observes compatibility adjustments before visible output.
  public let compatibilityEventObserver: CompatibilityEventObserver?
  /// Observes completed message usage before final schema validation.
  public let tokenUsageObserver: TokenUsageObserver?
  private let strictTools = OSAllocatedUnfairLock(initialState: true)

  /// The resolved Messages endpoint, including the gateway prefix.
  public var endpointURL: URL {
    EndpointURLResolver.resolve(baseURL: executorConfiguration.baseURL, target: .anthropicMessages)
  }

  /// Creates a Messages model with stateless transcript replay and strict compatibility by default.
  public init(
    modelID: String,
    baseURL: URL = Self.defaultBaseURL,
    authentication: RemoteAuthentication,
    options: AnthropicMessagesOptions = .init(),
    capabilities: LanguageModelCapabilities = LanguageModelCapabilities([
      .vision, .guidedGeneration, .reasoning, .toolCalling,
    ]),
    transport: any HTTPTransport = URLSessionHTTPTransport.shared,
    extraHeaders: [String: String] = [:],
    outboundRequestObserver: OutboundRequestObserver? = nil,
    compatibilityEventObserver: CompatibilityEventObserver? = nil,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.executorConfiguration = .init(baseURL: baseURL, modelID: modelID, options: options)
    self.capabilities = capabilities
    self.authentication = authentication
    self.transport = transport
    self.extraHeaders = extraHeaders
    self.outboundRequestObserver = outboundRequestObserver
    self.compatibilityEventObserver = compatibilityEventObserver
    self.tokenUsageObserver = tokenUsageObserver
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    /// Reports the data attachments accepted by this model.
    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
      BridgedGenerationRequest.supportsDataAttachmentType(
        type, capabilities: capabilities, pdfAttachments: executorConfiguration.options.pdfAttachments,
      )
    }
  #endif
}
