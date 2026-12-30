/// Shared protocol adopted by all dialect-specific model options types.
///
/// Exposes the universal execution and local image-encoding settings shared across
/// OpenAI Chat Completions, OpenAI Responses, and Google Gemini Interactions so
/// generic helpers can configure every adapter uniformly via ``RemoteModelConfigurable``.
public protocol RemoteModelOptions: Sendable, Hashable {
  /// Inference timeouts and retries.
  var execution: ExecutionPolicy { get set }
  /// Local encoding for images when the model supports vision.
  var imageEncoding: ImageEncoding { get set }
}

/// Shared construction-time configuration protocol adopted by all endpoint model configuration containers.
///
/// Protocol option properties on ``options`` are forwarded via `@dynamicMemberLookup`, allowing
/// generic multi-vendor helpers to mutate common options and attach ``tokenUsageObserver`` across
/// `RemoteModelConfiguration`, `CompatibleModelConfiguration`, and `OpenRouter.ModelConfiguration`
/// without weakening endpoint tag isolation.
@dynamicMemberLookup
public protocol RemoteModelConfigurable<Options>: Sendable {
  /// The dialect-specific protocol options type configured by this container.
  associatedtype Options: RemoteModelOptions

  /// Protocol options seeded with the endpoint's defaults.
  var options: Options { get set }

  /// Optional callback invoked with token usage reported for completed turns.
  var tokenUsageObserver: TokenUsageObserver? { get set }
}

extension RemoteModelConfigurable {
  /// Forwards read and write access to mutable properties on ``options``.
  public subscript<Value>(dynamicMember keyPath: WritableKeyPath<Options, Value>) -> Value {
    get { options[keyPath: keyPath] }
    set { options[keyPath: keyPath] = newValue }
  }
}

/// Construction-time configuration passed to the `configure` closure of official endpoint model factories.
///
/// Protocol option properties on ``options`` are forwarded via `@dynamicMemberLookup` from
/// ``RemoteModelConfigurable``, allowing direct mutations such as
/// `$0.execution.retryPolicy = .disabled` alongside whole-value assignment to ``options`` and
/// optional ``tokenUsageObserver`` registration.
public struct RemoteModelConfiguration<Options: RemoteModelOptions>: RemoteModelConfigurable {
  /// Protocol options seeded with the endpoint's defaults.
  public var options: Options
  /// Optional callback invoked with token usage reported for completed turns.
  public var tokenUsageObserver: TokenUsageObserver?

  package init(options: Options, tokenUsageObserver: TokenUsageObserver? = nil) {
    self.options = options
    self.tokenUsageObserver = tokenUsageObserver
  }
}
