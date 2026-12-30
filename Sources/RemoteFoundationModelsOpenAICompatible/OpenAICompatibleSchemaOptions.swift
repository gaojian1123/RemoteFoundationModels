import RemoteFoundationModelsCore
import RemoteFoundationModelsOpenAI

/// Wire schema variations for third-party OpenAI-compatible gateways.
///
/// Adjusts how value constraints and strict non-object roots are sent over the wire while always
/// preserving client-side validation against the original `GenerationSchema`.
public struct OpenAICompatibleSchemaOptions: Sendable, Hashable {
  /// How a gateway schema expresses value constraints on the wire.
  @nonexhaustive
  public enum ConstraintEncoding: String, Sendable, Hashable, Codable {
    /// Keep value constraints (`minimum`, `maxItems`, `pattern`, etc.) as JSON Schema keywords.
    case keywords
    /// Move bounds, counts, lengths, patterns, and formats into `description` hints for gateways
    /// with limited JSON Schema support.
    case descriptionHints

    var coreEncoding: PreparedGenerationSchema.ConstraintEncoding {
      switch self {
      case .keywords: .keywords
      case .descriptionHints: .descriptionHints
      }
    }
  }

  /// How structured output schemas express value constraints.
  public var outputConstraintEncoding: ConstraintEncoding
  /// How function tool parameter schemas express value constraints.
  public var toolConstraintEncoding: ConstraintEncoding
  /// Whether strict scalar and array structured output roots use the `{"value": ...}` envelope.
  ///
  /// Defaults to `true`. Set to `false` for gateways that accept bare non-object roots.
  /// Has no effect on non-strict output, object roots, `json_object`, or function parameters.
  public var wrapsNonObjectRoots: Bool

  /// Default gateway schema options (keyword constraints and strict non-object root wrapping).
  public static let `default` = Self()

  /// Creates explicit wire schema variations for a third-party gateway.
  public init(
    outputConstraintEncoding: ConstraintEncoding = .keywords,
    toolConstraintEncoding: ConstraintEncoding = .keywords,
    wrapsNonObjectRoots: Bool = true,
  ) {
    self.outputConstraintEncoding = outputConstraintEncoding
    self.toolConstraintEncoding = toolConstraintEncoding
    self.wrapsNonObjectRoots = wrapsNonObjectRoots
  }

  func apply(to base: OpenAISchemaPolicy) -> OpenAISchemaPolicy {
    let outputEncoding: PreparedGenerationSchema.Encoding
    let wraps: Bool
    switch base.outputEncoding {
    case .jsonSchema(let strict, _):
      outputEncoding = .jsonSchema(strict: strict, constraintEncoding: outputConstraintEncoding.coreEncoding)
      wraps = wrapsNonObjectRoots
    case .jsonObject:
      outputEncoding = .jsonObject
      wraps = false
    case .gemini:
      outputEncoding = base.outputEncoding
      wraps = false
    }

    let toolEncoding: PreparedGenerationSchema.Encoding
    switch base.toolEncoding {
    case .jsonSchema(let strict, _):
      toolEncoding = .jsonSchema(strict: strict, constraintEncoding: toolConstraintEncoding.coreEncoding)
    case .jsonObject, .gemini:
      toolEncoding = base.toolEncoding
    }

    return OpenAISchemaPolicy(
      outputEncoding: outputEncoding,
      toolEncoding: toolEncoding,
      wrapsNonObjectRoots: wraps,
    )
  }
}
