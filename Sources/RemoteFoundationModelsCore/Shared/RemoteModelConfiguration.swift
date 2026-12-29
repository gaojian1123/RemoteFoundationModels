/// Construction-time configuration passed to the `configure` closure of official endpoint model factories.
///
/// Protocol option properties on ``options`` are forwarded via `@dynamicMemberLookup`, allowing
/// direct mutations such as `$0.execution.retryPolicy = .disabled` alongside whole-value assignment
/// to ``options`` and optional ``tokenUsageObserver`` registration.
@dynamicMemberLookup
public struct RemoteModelConfiguration<Options: Sendable>: Sendable {
  /// Protocol options seeded with the endpoint's defaults.
  public var options: Options
  /// Optional callback invoked with token usage reported for completed turns.
  public var tokenUsageObserver: TokenUsageObserver?

  package init(options: Options, tokenUsageObserver: TokenUsageObserver? = nil) {
    self.options = options
    self.tokenUsageObserver = tokenUsageObserver
  }

  /// Forwards read and write access to mutable properties on ``options``.
  public subscript<Value>(dynamicMember keyPath: WritableKeyPath<Options, Value>) -> Value {
    get { options[keyPath: keyPath] }
    set { options[keyPath: keyPath] = newValue }
  }
}
