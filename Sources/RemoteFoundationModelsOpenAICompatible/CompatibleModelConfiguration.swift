public import RemoteFoundationModelsCore

/// Construction-time configuration passed to the `configure` closure of third-party OpenAI-compatible
/// gateway and vendor preset model factories (generic compatible, DeepSeek, Ollama, and vLLM).
///
/// Protocol option properties on ``options`` are forwarded via `@dynamicMemberLookup`, while
/// gateway wire variations live under ``compatible``.
@dynamicMemberLookup
public struct CompatibleModelConfiguration<Options: Sendable, CompatibleOptions: Sendable>: Sendable {
  /// Protocol options seeded with the endpoint preset's defaults.
  public var options: Options
  /// Gateway wire-variation options seeded with the endpoint preset's defaults.
  public var compatible: CompatibleOptions
  /// Optional callback invoked with token usage reported for completed turns.
  public var tokenUsageObserver: TokenUsageObserver?

  init(
    options: Options,
    compatible: CompatibleOptions,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.options = options
    self.compatible = compatible
    self.tokenUsageObserver = tokenUsageObserver
  }

  /// Forwards read and write access to mutable properties on ``options``.
  public subscript<Value>(dynamicMember keyPath: WritableKeyPath<Options, Value>) -> Value {
    get { options[keyPath: keyPath] }
    set { options[keyPath: keyPath] = newValue }
  }
}

extension OpenRouter {
  /// Construction-time configuration passed to the `configure` closure of OpenRouter model factories.
  ///
  /// Protocol option properties on ``options`` are forwarded via `@dynamicMemberLookup`, while
  /// OpenRouter routing, fallback, and reasoning-replay preferences live under ``openRouter``.
  @dynamicMemberLookup
  public struct ModelConfiguration<Options: Sendable>: Sendable {
    /// Protocol options seeded with the dialect's defaults.
    public var options: Options
    /// OpenRouter routing, fallback, and reasoning-replay preferences.
    public var openRouter: OpenRouter.Options
    /// Optional callback invoked with token usage reported for completed turns.
    public var tokenUsageObserver: TokenUsageObserver?
    /// Optional callback invoked with OpenRouter billed cost, upstream provider, and served model metadata.
    public var responseMetadataObserver: OpenRouter.ResponseMetadataObserver?

    init(
      options: Options,
      openRouter: OpenRouter.Options = .default,
      tokenUsageObserver: TokenUsageObserver? = nil,
      responseMetadataObserver: OpenRouter.ResponseMetadataObserver? = nil,
    ) {
      self.options = options
      self.openRouter = openRouter
      self.tokenUsageObserver = tokenUsageObserver
      self.responseMetadataObserver = responseMetadataObserver
    }

    /// Forwards read and write access to mutable properties on ``options``.
    public subscript<Value>(dynamicMember keyPath: WritableKeyPath<Options, Value>) -> Value {
      get { options[keyPath: keyPath] }
      set { options[keyPath: keyPath] = newValue }
    }
  }
}
