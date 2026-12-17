import Foundation

/// Token usage snapshot reported by a remote `LanguageModel` after an inference attempt finishes,
/// including attempts whose output later fails client-side schema or `@Guide` validation.
///
/// Follows Apple `FoundationModels`' inclusive output convention: ``outputTokens`` includes
/// ``reasoningTokens`` (for ``GeminiInteractionsModel``, `outputTokens = total_output_tokens +
/// total_thought_tokens` and `reasoningTokens = total_thought_tokens`). Failed and cancelled
/// attempts are excluded from accumulated usage.
public struct RemoteTokenUsage: Sendable, Hashable, Codable {
  /// Number of prompt/input tokens billed or reported for the attempt (clamped to `>= 0`).
  public var inputTokens: Int {
    didSet { inputTokens = max(0, inputTokens) }
  }
  /// Number of generated output tokens, including reasoning tokens when applicable
  /// (clamped to `>= 0`).
  public var outputTokens: Int {
    didSet { outputTokens = max(0, outputTokens) }
  }
  /// Number of input tokens served from a server-side prompt cache (clamped to `>= 0`).
  public var cachedInputTokens: Int {
    didSet { cachedInputTokens = max(0, cachedInputTokens) }
  }
  /// Number of internal reasoning/thinking tokens reported within output usage (clamped to `>= 0`).
  public var reasoningTokens: Int {
    didSet { reasoningTokens = max(0, reasoningTokens) }
  }

  /// Token usage snapshot with all counters set to zero.
  public static let zero = RemoteTokenUsage()

  /// Creates a token usage snapshot, clamping negative counts to zero.
  public init(
    inputTokens: Int = 0,
    outputTokens: Int = 0,
    cachedInputTokens: Int = 0,
    reasoningTokens: Int = 0,
  ) {
    self.inputTokens = max(0, inputTokens)
    self.outputTokens = max(0, outputTokens)
    self.cachedInputTokens = max(0, cachedInputTokens)
    self.reasoningTokens = max(0, reasoningTokens)
  }

  /// Decodes a token usage snapshot, clamping negative counts to zero.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      inputTokens: try container.decode(Int.self, forKey: .inputTokens),
      outputTokens: try container.decode(Int.self, forKey: .outputTokens),
      cachedInputTokens: try container.decode(Int.self, forKey: .cachedInputTokens),
      reasoningTokens: try container.decode(Int.self, forKey: .reasoningTokens),
    )
  }

  /// Sum of `inputTokens` and `outputTokens`.
  public var totalTokens: Int {
    inputTokens + outputTokens
  }

  /// Whether all token counters are zero.
  public var isZero: Bool {
    inputTokens == 0 && outputTokens == 0 && cachedInputTokens == 0 && reasoningTokens == 0
  }
}

/// Optional observer invoked by remote `LanguageModel` implementations whenever an inference attempt
/// reports token usage (even if downstream client-side schema validation throws `GeneratedContent.ParsingError`).
public typealias TokenUsageObserver = @Sendable (RemoteTokenUsage) -> Void
