import Foundation

/// Token usage snapshot reported by a remote `LanguageModel` after an inference attempt finishes,
/// including attempts whose output later fails client-side schema or `@Guide` validation.
public struct RemoteTokenUsage: Sendable, Hashable, Codable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedInputTokens: Int
    public var reasoningTokens: Int

    public static let zero = RemoteTokenUsage()

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        reasoningTokens: Int = 0
    ) {
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.cachedInputTokens = max(0, cachedInputTokens)
        self.reasoningTokens = max(0, reasoningTokens)
    }

    public var totalTokens: Int {
        inputTokens + outputTokens
    }

    public var isZero: Bool {
        inputTokens == 0 && outputTokens == 0 && cachedInputTokens == 0 && reasoningTokens == 0
    }
}

/// Optional observer invoked by remote `LanguageModel` implementations whenever an inference attempt
/// reports token usage (even if downstream client-side schema validation throws `GeneratedContent.ParsingError`).
public typealias TokenUsageObserver = @Sendable (RemoteTokenUsage) -> Void
