import Foundation
import FoundationModels
#if canImport(FoundationModels, _version: 2.1.14)
  import UniformTypeIdentifiers
#endif

/// Protocol-agnostic, pre-normalized view of a `LanguageModelExecutorGenerationRequest`.
///
/// Performs a single pre-scan to pair tool calls with outputs and locate the last `.prompt` anchor,
/// prunes prior-turn reasoning and orphaned tool outputs before reading segments or encoding images,
/// coalesces consecutive assistant entries, normalizes options, and encodes retained image attachments.
struct BridgedGenerationRequest: Sendable {
  /// Ordered conversation turn ready for protocol-specific wire encoding.
  enum Turn: Sendable {
    case instructions(String)
    case prompt(Content)
    case assistant(AssistantTurn)
    case toolOutput(id: String, toolName: String, content: Content)
  }

  /// Normalized multimodal content extracted from a `.prompt` or `.toolOutput` entry.
  struct Content: Sendable, Equatable {
    /// Single ordered text, image, or PDF part within a normalized content payload.
    enum Part: Sendable, Equatable {
      case text(String)
      case image(EncodedImage, label: String?)
      case pdf(Data, label: String?)
    }

    let parts: [Part]
    let hasImages: Bool
    let hasPDFs: Bool
    let plainText: String

    var hasAttachments: Bool {
      hasImages || hasPDFs
    }

    var isEmpty: Bool {
      parts.isEmpty
    }

    init(parts: [Part]) {
      self.parts = parts
      var hasImages = false
      var hasPDFs = false
      var textParts: [String] = []
      for part in parts {
        switch part {
        case .text(let value):
          if !value.isEmpty {
            textParts.append(value)
          }
        case .image:
          hasImages = true
        case .pdf:
          hasPDFs = true
        }
      }
      self.hasImages = hasImages
      self.hasPDFs = hasPDFs
      self.plainText = textParts.joined(separator: "\n")
    }

    /// Maps normalized content parts into wire-specific blocks, injecting any non-empty attachment
    /// label as a preceding text block and optionally emitting an empty text block when empty.
    func mapParts<Encoded>(
      emptyTextFallback: Bool = false,
      text: (String) -> Encoded,
      image: (EncodedImage) -> Encoded,
      pdf: (Data) -> Encoded,
    ) -> [Encoded] {
      var encoded: [Encoded] = []
      encoded.reserveCapacity(parts.count)
      for part in parts {
        switch part {
        case .text(let value):
          if !value.isEmpty {
            encoded.append(text(value))
          }
        case .image(let encodedImage, let label):
          if let label = BridgedGenerationRequest.trimmedNonEmpty(label) {
            encoded.append(text(label))
          }
          encoded.append(image(encodedImage))
        case .pdf(let pdfData, let label):
          if let label = BridgedGenerationRequest.trimmedNonEmpty(label) {
            encoded.append(text(label))
          }
          encoded.append(pdf(pdfData))
        }
      }
      if encoded.isEmpty && emptyTextFallback {
        encoded.append(text(""))
      }
      return encoded
    }

    /// Collapses text-only content via `plainText`, or encodes multimodal content via `multimodal`.
    func fold<Result, Encoded>(
      plainText: (String) -> Result,
      multimodal: ([Encoded]) -> Result,
      textPart: (String) -> Encoded,
      imagePart: (EncodedImage) -> Encoded,
      pdfPart: (Data) -> Encoded,
    ) -> Result {
      guard hasAttachments else {
        return plainText(self.plainText)
      }
      return multimodal(mapParts(emptyTextFallback: false, text: textPart, image: imagePart, pdf: pdfPart))
    }
  }

  /// Coalesced assistant turn preserving original transcript item order and indices.
  struct AssistantTurn: Sendable {
    /// Single retained assistant item paired with its original index in `Transcript`.
    enum Item: Sendable {
      case reasoning(Transcript.Reasoning, plainText: String, transcriptIndex: Int)
      case response(Transcript.Response, plainText: String, transcriptIndex: Int)
      case toolCall(Transcript.ToolCall, transcriptIndex: Int)
    }

    let items: [Item]

    var joinedResponseText: String {
      items.compactMap { item -> String? in
        guard case .response(_, let plainText, _) = item, !plainText.isEmpty else {
          return nil
        }
        return plainText
      }.joined(separator: "\n")
    }

    var reasonings: [Transcript.Reasoning] {
      items.compactMap { item -> Transcript.Reasoning? in
        guard case .reasoning(let reasoning, _, _) = item else { return nil }
        return reasoning
      }
    }

    var toolCalls: [Transcript.ToolCall] {
      items.compactMap { item -> Transcript.ToolCall? in
        guard case .toolCall(let call, _) = item else { return nil }
        return call
      }
    }
  }

  /// Normalized generation, sampling, reasoning, and tool-calling options.
  struct Options: Sendable {
    /// Effective tool calling choice after reconciling tool definitions and `toolCallingMode`.
    enum ToolChoice: Sendable, Equatable {
      case none
      case allowed
      case required
    }

    /// Non-empty active tool definitions paired with their resolved non-`.none` choice.
    struct ActiveTools: Sendable {
      enum Choice: Sendable, Equatable {
        case allowed
        case required
      }

      let definitions: [Transcript.ToolDefinition]
      let choice: Choice
    }

    /// Folded sampling controls (`.greedy` folds into `temperature = 0.0` when unset).
    struct Sampling: Sendable, Equatable {
      let temperature: Double?
      let topP: Double?
      let topK: Int?
      let seed: Int64?
    }

    let effectiveTools: [Transcript.ToolDefinition]
    let toolChoice: ToolChoice
    let reasoningEffort: String?
    let sampling: Sampling
    let maximumResponseTokens: Int?

    var hasActiveTools: Bool {
      !effectiveTools.isEmpty
    }

    var activeTools: ActiveTools? {
      guard !effectiveTools.isEmpty else { return nil }
      switch toolChoice {
      case .required:
        return ActiveTools(definitions: effectiveTools, choice: .required)
      case .allowed:
        return ActiveTools(definitions: effectiveTools, choice: .allowed)
      case .none:
        return nil
      }
    }

    init(
      request: LanguageModelExecutorGenerationRequest,
      defaultReasoningEffort: String? = nil,
    ) {
      let mode = request.generationOptions.toolCallingMode
      if request.enabledToolDefinitions.isEmpty || mode?.kind == .disallowed {
        self.effectiveTools = []
        self.toolChoice = .none
      } else {
        self.effectiveTools = request.enabledToolDefinitions
        switch mode?.kind {
        case .required:
          self.toolChoice = .required
        case .allowed, .none, .disallowed:
          self.toolChoice = .allowed
        @unknown default:
          self.toolChoice = .allowed
        }
      }

      self.reasoningEffort = BridgedGenerationRequest.resolveReasoningEffort(
        requestLevel: request.contextOptions.reasoningLevel,
        defaultEffort: defaultReasoningEffort,
      )

      var temperature = request.generationOptions.temperature
      var topP: Double?
      var topK: Int?
      var seed: Int64?
      if let samplingMode = request.generationOptions.samplingMode {
        switch samplingMode.kind {
        case .greedy:
          if temperature == nil {
            temperature = 0.0
          }
        case .randomProbabilityThreshold(let threshold, let rawSeed):
          topP = threshold
          if let rawSeed {
            seed = Int64(min(rawSeed, UInt64(Int64.max)))
          }
        case .randomTopK(let k, let rawSeed):
          topK = k
          if let rawSeed {
            seed = Int64(min(rawSeed, UInt64(Int64.max)))
          }
        @unknown default:
          break
        }
      }
      self.sampling = Sampling(temperature: temperature, topP: topP, topK: topK, seed: seed)
      self.maximumResponseTokens = request.generationOptions.maximumResponseTokens
    }
  }

  private struct PreScan {
    let pairedToolCallIDs: Set<String>
    let lastPromptIndex: Int?

    init(transcript: Transcript) {
      var callIDs: Set<String> = []
      var outputIDs: Set<String> = []
      var lastPromptIndex: Int?

      for (index, entry) in transcript.enumerated() {
        switch entry {
        case .prompt:
          lastPromptIndex = index
        case .toolCalls(let calls):
          for call in calls {
            callIDs.insert(call.id)
          }
        case .toolOutput(let output):
          outputIDs.insert(output.id)
        case .instructions, .response, .reasoning:
          break
        #if canImport(FoundationModels, _version: 2.1.14)
          case .data:
            break
        #endif
        @unknown default:
          break
        }
      }

      self.pairedToolCallIDs = callIDs.intersection(outputIDs)
      self.lastPromptIndex = lastPromptIndex
    }
  }

  let instructions: String?
  let turns: [Turn]
  let hasImageAttachments: Bool
  let hasPDFAttachments: Bool
  let schema: GenerationSchema?
  let options: Options

  init(
    _ request: LanguageModelExecutorGenerationRequest,
    imageEncoding: ImageEncoding = .default,
    pdfAttachments: PDFAttachmentOptions? = nil,
    capabilities: LanguageModelCapabilities = LanguageModelCapabilities([.vision]),
    replaysPriorTurnReasoning: Bool = false,
    defaultReasoningEffort: String? = nil,
    imageCache: EncodedImageCache = .shared,
  ) throws {
    let preScan = PreScan(transcript: request.transcript)

    var instructionParts: [String] = []
    var turns: [Turn] = []
    var pendingAssistantItems: [AssistantTurn.Item] = []
    var hasImageAttachments = false
    var hasPDFAttachments = false
    var totalPDFBytes = 0

    func flushPendingAssistant() {
      guard !pendingAssistantItems.isEmpty else { return }
      turns.append(.assistant(AssistantTurn(items: pendingAssistantItems)))
      pendingAssistantItems.removeAll(keepingCapacity: true)
    }

    for (index, entry) in request.transcript.enumerated() {
      switch entry {
      case .instructions(let instructionsEntry):
        flushPendingAssistant()
        let text = try Self.plainText(
          from: instructionsEntry.segments,
          sourceEntry: entry,
          rejectAttachments: true,
        )
        if !text.isEmpty {
          instructionParts.append(text)
          turns.append(.instructions(text))
        }

      case .prompt(let prompt):
        flushPendingAssistant()
        let content = try Self.encodeContent(
          from: prompt.segments,
          imageEncoding: imageEncoding,
          pdfAttachments: pdfAttachments,
          capabilities: capabilities,
          allowsPDFs: true,
          totalPDFBytes: &totalPDFBytes,
          imageCache: imageCache,
          sourceEntry: entry,
        )
        if content.hasImages {
          hasImageAttachments = true
        }
        if content.hasPDFs {
          hasPDFAttachments = true
        }
        turns.append(.prompt(content))

      case .reasoning(let reasoning):
        if !replaysPriorTurnReasoning, let lastPromptIndex = preScan.lastPromptIndex, index <= lastPromptIndex {
          continue
        }
        let text = try Self.plainText(from: reasoning.segments, sourceEntry: entry)
        pendingAssistantItems.append(.reasoning(reasoning, plainText: text, transcriptIndex: index))

      case .response(let response):
        let text = try Self.plainText(from: response.segments, sourceEntry: entry)
        pendingAssistantItems.append(.response(response, plainText: text, transcriptIndex: index))

      case .toolCalls(let calls):
        for call in calls where preScan.pairedToolCallIDs.contains(call.id) {
          pendingAssistantItems.append(.toolCall(call, transcriptIndex: index))
        }

      case .toolOutput(let output):
        flushPendingAssistant()
        guard preScan.pairedToolCallIDs.contains(output.id) else {
          continue
        }
        let content = try Self.encodeContent(
          from: output.segments,
          imageEncoding: imageEncoding,
          pdfAttachments: pdfAttachments,
          capabilities: capabilities,
          allowsPDFs: false,
          totalPDFBytes: &totalPDFBytes,
          imageCache: imageCache,
          sourceEntry: entry,
        )
        if content.hasImages {
          hasImageAttachments = true
        }
        turns.append(.toolOutput(id: output.id, toolName: output.toolName, content: content))

      #if canImport(FoundationModels, _version: 2.1.14)
        case .data:
          continue
      #endif

      @unknown default:
        continue
      }
    }

    flushPendingAssistant()

    self.instructions = instructionParts.isEmpty ? nil : instructionParts.joined(separator: "\n\n")
    self.turns = turns
    self.hasImageAttachments = hasImageAttachments
    self.hasPDFAttachments = hasPDFAttachments
    self.schema = request.schema
    self.options = Options(request: request, defaultReasoningEffort: defaultReasoningEffort)
  }

  /// Returns top-level aggregated instructions optionally followed by `extra` separated by `"\n\n"`.
  func joinedInstructions(appending extra: String?) -> String? {
    guard let extra, !extra.isEmpty else {
      return instructions
    }
    guard let instructions, !instructions.isEmpty else {
      return extra
    }
    return "\(instructions)\n\n\(extra)"
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    /// Reports whether a model with `capabilities` accepts OS 27.2 data attachments of `type`.
    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    static func supportsDataAttachmentType(
      _ type: UTType,
      capabilities: LanguageModelCapabilities,
      pdfAttachments: PDFAttachmentOptions? = nil,
    ) -> Bool {
      guard capabilities.contains(.vision) else {
        return false
      }
      if type.conforms(to: .image) {
        return true
      }
      if type.conforms(to: .pdf) {
        return (pdfAttachments?.maxTotalBytes ?? 0) > 0
      }
      return false
    }
  #endif

  // MARK: - Private Normalization Helpers

  private static func trimmedNonEmpty(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func resolveReasoningEffort(
    requestLevel: ContextOptions.ReasoningLevel?,
    defaultEffort: String?,
  ) -> String? {
    guard let requestLevel else {
      return trimmedNonEmpty(defaultEffort)
    }
    switch requestLevel {
    case .light:
      return "low"
    case .moderate:
      return "medium"
    case .deep:
      return "high"
    case .custom(let raw):
      return trimmedNonEmpty(raw)
    @unknown default:
      return nil
    }
  }

  private static func plainText(
    from segments: [Transcript.Segment],
    sourceEntry: Transcript.Entry,
    rejectAttachments: Bool = false,
  ) throws -> String {
    var parts: [String] = []
    for segment in segments {
      switch segment {
      case .text(let textSegment):
        if !textSegment.content.isEmpty {
          parts.append(textSegment.content)
        }
      case .structure(let structuredSegment):
        let json = structuredSegment.content.jsonString
        if !json.isEmpty {
          parts.append(json)
        }
      case .attachment:
        if rejectAttachments {
          throw LanguageModelError.unsupportedTranscriptContent(
            .init(
              unsupportedContent: [sourceEntry],
              debugDescription: "Attachments are not supported inside system instructions.",
            )
          )
        }
      @unknown default:
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "Unsupported transcript segment kind.",
          )
        )
      }
    }
    return parts.joined(separator: "\n")
  }

  private static func encodeContent(
    from segments: [Transcript.Segment],
    imageEncoding: ImageEncoding,
    pdfAttachments: PDFAttachmentOptions?,
    capabilities: LanguageModelCapabilities,
    allowsPDFs: Bool,
    totalPDFBytes: inout Int,
    imageCache: EncodedImageCache,
    sourceEntry: Transcript.Entry,
  ) throws -> Content {
    var parts: [Content.Part] = []
    parts.reserveCapacity(segments.count)

    for segment in segments {
      switch segment {
      case .text(let textSegment):
        if !textSegment.content.isEmpty {
          parts.append(.text(textSegment.content))
        }
      case .structure(let structuredSegment):
        let json = structuredSegment.content.jsonString
        if !json.isEmpty {
          parts.append(.text(json))
        }
      case .attachment(let attachmentSegment):
        let part = try encodeAttachment(
          attachmentSegment,
          imageEncoding: imageEncoding,
          pdfAttachments: pdfAttachments,
          capabilities: capabilities,
          allowsPDFs: allowsPDFs,
          totalPDFBytes: &totalPDFBytes,
          imageCache: imageCache,
          sourceEntry: sourceEntry,
        )
        parts.append(part)
      @unknown default:
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "Unsupported transcript segment kind.",
          )
        )
      }
    }

    return Content(parts: parts)
  }

  private static func encodeAttachment(
    _ attachmentSegment: Transcript.AttachmentSegment,
    imageEncoding: ImageEncoding,
    pdfAttachments: PDFAttachmentOptions?,
    capabilities: LanguageModelCapabilities,
    allowsPDFs: Bool,
    totalPDFBytes: inout Int,
    imageCache: EncodedImageCache,
    sourceEntry: Transcript.Entry,
  ) throws -> Content.Part {
    let label = trimmedNonEmpty(attachmentSegment.label)
    switch attachmentSegment.content {
    case .image(let imageAttachment):
      let encoded: EncodedImage
      if let fileURL = imageAttachment.url, fileURL.isFileURL {
        do {
          encoded = try imageCache.encodedImage(
            forFileURL: fileURL,
            orientation: imageAttachment.orientation,
            encoding: imageEncoding,
          )
        } catch {
          encoded = try imageCache.encodedImage(
            forCGImage: imageAttachment.cgImage,
            orientation: imageAttachment.orientation,
            encoding: imageEncoding,
          )
        }
      } else {
        encoded = try imageCache.encodedImage(
          forCGImage: imageAttachment.cgImage,
          orientation: imageAttachment.orientation,
          encoding: imageEncoding,
        )
      }
      return .image(encoded, label: label)

    #if canImport(FoundationModels, _version: 2.1.14)
      case .data(let dataAttachment):
        if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
          if dataAttachment.contentType.conforms(to: .image) {
            let encoded = try imageCache.encodedImage(
              forData: dataAttachment.content,
              orientation: nil,
              encoding: imageEncoding,
            )
            return .image(encoded, label: label)
          }
          if dataAttachment.contentType.conforms(to: .pdf) {
            let validated = try validatePDFData(
              dataAttachment.content,
              allowsPDFs: allowsPDFs,
              pdfAttachments: pdfAttachments,
              capabilities: capabilities,
              totalPDFBytes: &totalPDFBytes,
              sourceEntry: sourceEntry,
            )
            return .pdf(validated, label: label)
          }
          throw LanguageModelError.unsupportedTranscriptContent(
            .init(
              unsupportedContent: [sourceEntry],
              debugDescription:
                "Unsupported data attachment type '\(dataAttachment.contentType.identifier)'; only image and opt-in PDF attachments are supported.",
            )
          )
        }
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "Data attachments require OS 27.2 or later.",
          )
        )
    #endif

    @unknown default:
      throw LanguageModelError.unsupportedTranscriptContent(
        .init(
          unsupportedContent: [sourceEntry],
          debugDescription: "Unsupported transcript attachment kind.",
        )
      )
    }
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    private static let pdfHeaderBytes: [UInt8] = [0x25, 0x50, 0x44, 0x46, 0x2D]  // "%PDF-"

    private static func validatePDFData(
      _ data: Data,
      allowsPDFs: Bool,
      pdfAttachments: PDFAttachmentOptions?,
      capabilities: LanguageModelCapabilities,
      totalPDFBytes: inout Int,
      sourceEntry: Transcript.Entry,
    ) throws -> Data {
      guard allowsPDFs else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "PDF attachments are only supported in user prompt entries.",
          )
        )
      }
      guard let pdfOptions = pdfAttachments else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "PDF attachments are disabled; configure pdfAttachments to opt in.",
          )
        )
      }
      guard pdfOptions.maxTotalBytes > 0 else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "PDF attachment maxTotalBytes must be positive.",
          )
        )
      }
      guard capabilities.contains(.vision) else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "PDF attachments require a model configured with the .vision capability.",
          )
        )
      }
      guard !data.isEmpty else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "PDF attachment data must not be empty.",
          )
        )
      }
      guard data.count >= pdfHeaderBytes.count, data.starts(with: pdfHeaderBytes) else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "PDF attachment data must begin with the '%PDF-' header.",
          )
        )
      }
      let (nextTotal, overflow) = totalPDFBytes.addingReportingOverflow(data.count)
      if overflow || nextTotal > pdfOptions.maxTotalBytes {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription:
              "Aggregate PDF attachment size exceeds the configured limit of \(pdfOptions.maxTotalBytes) bytes.",
          )
        )
      }
      totalPDFBytes = nextTotal
      return data
    }
  #endif
}
