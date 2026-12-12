import Foundation
package import FoundationModels
package import RemoteFoundationModelsWire

package extension WireCapability {
    var foundationModelsCapability: LanguageModelCapabilities.Capability {
        switch self {
        case .vision:
            return .vision
        case .guidedGeneration:
            return .guidedGeneration
        case .reasoning:
            return .reasoning
        case .toolCalling:
            return .toolCalling
        }
    }
}

package extension WireErrorClassification {
    /// Converts a wire-layer classification into Apple `LanguageModelError`,
    /// `GeneratedContent.ParsingError`, `CancellationError`, or `RemoteModelError`.
    func toFoundationModelsError() -> any Error {
        switch self {
        case .remote(let error):
            return error
        case .rateLimited(let resetDate, _, _, let message):
            return LanguageModelError.rateLimited(
                .init(resetDate: resetDate, debugDescription: message)
            )
        case .timeout(let message):
            return LanguageModelError.timeout(
                .init(debugDescription: message)
            )
        case .contextSizeExceeded(let contextSize, let tokenCount, let message):
            return LanguageModelError.contextSizeExceeded(
                .init(contextSize: contextSize, tokenCount: tokenCount, debugDescription: message)
            )
        case .guardrailViolation(_, let message):
            return LanguageModelError.guardrailViolation(
                .init(debugDescription: message)
            )
        case .refusal(let explanation, let message):
            return LanguageModelError.refusal(
                .init(explanation: explanation, debugDescription: message)
            )
        case .unsupportedCapability(let capability, let message):
            return LanguageModelError.unsupportedCapability(
                .init(capability: capability.foundationModelsCapability, debugDescription: message)
            )
        case .unsupportedGenerationGuide(let schemaName, let message):
            return LanguageModelError.unsupportedGenerationGuide(
                .init(schemaName: schemaName, debugDescription: message)
            )
        case .parsingFailed(let rawContent, let message):
            return GeneratedContent.ParsingError(
                rawContent: rawContent,
                debugDescription: message
            )
        case .cancelled:
            return CancellationError()
        }
    }
}
