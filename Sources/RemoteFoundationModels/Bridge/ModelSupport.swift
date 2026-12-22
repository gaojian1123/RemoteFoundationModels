public import FoundationModels

/// The caller's description of a remote model's features and file inputs.
///
/// Each adapter uses its protocol preset when you omit `support`, including for custom
/// endpoints. Passing a value replaces the entire preset. Model discovery never changes it.
public struct ModelSupport: Sendable, Hashable {
  /// How a non-image file is presented to the model on OS 27.2 or later.
  public enum FileInput: Sendable, Hashable {
    /// Decode a supported UTF-8 file into text parts.
    case utf8Text
    /// Send a document of the specified format inline, without modifying its contents.
    case document(DocumentFormat)
  }

  /// Features declared to `FoundationModels`, including `.vision` for all image inputs.
  public var capabilities: Set<LanguageModelCapabilities.Capability>

  /// Non-image file inputs the model accepts.
  ///
  /// For example, `[.utf8Text, .document(.pdf)]` declares text files and PDFs.
  /// All adapters can encode every ``DocumentFormat``. The server may reject a declared
  /// format. This setting doesn't affect ordinary prompt text or images.
  public var fileInputs: Set<FileInput>

  /// Protocol-neutral support for vision, guided generation, reasoning, and tool calling without file inputs.
  public static let `default` = ModelSupport()

  /// Default support for ``OpenAIChatCompletionsModel``, including UTF-8 text files and PDFs.
  public static let openAIChatCompletions = ModelSupport(fileInputs: [.utf8Text, .document(.pdf)])

  /// Default support for ``OpenAIResponsesModel``, including text, PDFs, Office documents, and ODT.
  public static let openAIResponses = ModelSupport(
    fileInputs: [
      .utf8Text, .document(.pdf), .document(.doc), .document(.docx), .document(.xls),
      .document(.xlsx), .document(.ppt), .document(.pptx), .document(.odt),
    ]
  )

  /// Default support for ``GeminiInteractionsModel``, including text, PDFs, Office and OpenDocument files.
  public static let geminiInteractions = ModelSupport(
    fileInputs: [
      .utf8Text, .document(.pdf), .document(.doc), .document(.docx), .document(.dotx),
      .document(.xls), .document(.xlsx), .document(.ppt), .document(.pptx),
      .document(.odt), .document(.ods), .document(.odp),
    ]
  )

  /// Describes model support without a protocol preset, with no file inputs unless specified.
  public init(
    capabilities: Set<LanguageModelCapabilities.Capability> = [.vision, .guidedGeneration, .reasoning, .toolCalling],
    fileInputs: Set<FileInput> = [],
  ) {
    self.capabilities = capabilities
    self.fileInputs = fileInputs
  }

  var declaredCapabilities: LanguageModelCapabilities {
    LanguageModelCapabilities(Array(capabilities))
  }

  func require(_ capability: LanguageModelCapabilities.Capability, for feature: String) throws {
    guard capabilities.contains(capability) else {
      throw LanguageModelError.unsupportedCapability(
        .init(capability: capability, debugDescription: "The model doesn't declare support for \(feature).")
      )
    }
  }
}
