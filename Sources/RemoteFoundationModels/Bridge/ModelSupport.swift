public import FoundationModels
public import UniformTypeIdentifiers

/// The caller's description of a remote model's capabilities and input types.
///
/// Model discovery never changes this value. ``AttachmentPolicy`` can restrict support,
/// but can't enable capabilities the model lacks.
public struct ModelSupport: Sendable, Hashable {
  /// The complete set of supported features before applying the attachment policy.
  public var capabilities: Set<LanguageModelCapabilities.Capability>

  /// An optional allowlist of exact input types for `Transcript.DataAttachment`.
  ///
  /// `nil` adds no restriction. An empty set rejects all data attachments, but not native
  /// image attachments. Listing a type doesn't enable it in ``AttachmentPolicy`` or add
  /// support for formats the adapter can't encode.
  public var dataAttachmentTypes: Set<UTType>?

  /// Supports vision, guided generation, reasoning, and tool calling without an additional type filter.
  public static let `default` = ModelSupport()

  /// Describes model support without contacting the remote endpoint.
  public init(
    capabilities: Set<LanguageModelCapabilities.Capability> = [.vision, .guidedGeneration, .reasoning, .toolCalling],
    dataAttachmentTypes: Set<UTType>? = nil,
  ) {
    self.capabilities = capabilities
    self.dataAttachmentTypes = dataAttachmentTypes
  }

  func declaredCapabilities(for attachments: AttachmentPolicy) -> LanguageModelCapabilities {
    var declared = capabilities
    if permittedImageEncoding(for: attachments) == nil { declared.remove(.vision) }
    return LanguageModelCapabilities(Array(declared))
  }

  func require(_ capability: LanguageModelCapabilities.Capability, for feature: String) throws {
    guard capabilities.contains(capability) else {
      throw LanguageModelError.unsupportedCapability(
        .init(capability: capability, debugDescription: "The model doesn't declare support for \(feature).")
      )
    }
  }

  func permittedImageEncoding(for attachments: AttachmentPolicy) -> ImageEncoding? {
    capabilities.contains(.vision) ? attachments.image : nil
  }
}
