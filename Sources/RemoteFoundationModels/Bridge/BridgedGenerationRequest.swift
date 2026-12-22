import Foundation
import FoundationModels
import UniformTypeIdentifiers

/// Protocol-agnostic, pre-normalized view of a `LanguageModelExecutorGenerationRequest`.
///
/// Performs a single pre-scan to pair tool calls with outputs and locate the last `.prompt` anchor,
/// prunes prior-turn reasoning and orphaned tool outputs before reading segments or encoding images,
/// coalesces consecutive assistant entries, normalizes options, and prepares retained attachments.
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
    /// Single ordered part within a normalized content payload.
    enum Part: Sendable, Equatable {
      case text(String)
      case textAttachment(String, label: String?)
      case image(EncodedImage, label: String?)
      case document(InlineDocument, label: String?)
    }

    let parts: [Part]
    let hasAttachments: Bool
    let plainText: String

    var isEmpty: Bool {
      parts.isEmpty
    }

    init(parts: [Part]) {
      self.parts = parts
      var hasAttachments = false
      var textParts: [String] = []
      for part in parts {
        switch part {
        case .text(let value):
          if !value.isEmpty {
            textParts.append(value)
          }
        case .textAttachment, .image, .document:
          hasAttachments = true
        }
      }
      self.hasAttachments = hasAttachments
      self.plainText = textParts.joined(separator: "\n")
    }

    /// Maps normalized content parts into wire-specific blocks, injecting any non-empty attachment
    /// label as a preceding text block and optionally emitting an empty text block when empty.
    func mapParts<Encoded>(
      emptyTextFallback: Bool = false,
      text: (String) -> Encoded,
      image: (EncodedImage) -> Encoded,
      document: (InlineDocument) -> Encoded,
    ) -> [Encoded] {
      var encoded: [Encoded] = []
      encoded.reserveCapacity(parts.count)
      for part in parts {
        switch part {
        case .text(let value):
          if !value.isEmpty {
            encoded.append(text(value))
          }
        case .textAttachment(let value, let label):
          if let label { encoded.append(text(label)) }
          encoded.append(text(value))
        case .image(let encodedImage, let label):
          if let label = BridgedGenerationRequest.trimmedNonEmpty(label) {
            encoded.append(text(label))
          }
          encoded.append(image(encodedImage))
        case .document(let file, let label):
          if let label = BridgedGenerationRequest.trimmedNonEmpty(label) {
            encoded.append(text(label))
          }
          encoded.append(document(file))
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
      documentPart: (InlineDocument) -> Encoded,
    ) -> Result {
      guard hasAttachments else {
        return plainText(self.plainText)
      }
      return multimodal(mapParts(text: textPart, image: imagePart, document: documentPart))
    }
  }

  /// Coalesced assistant turn preserving original transcript item order and indices.
  struct AssistantTurn: Sendable {
    /// Single retained assistant item paired with its original index in `Transcript`.
    enum Item: Sendable {
      case reasoning(Transcript.Reasoning, plainText: String, transcriptIndex: Int)
      case response(Transcript.Response, plainText: String, transcriptIndex: Int)
      case toolCall(Transcript.ToolCall, transcriptIndex: Int, roundMetadata: [String: GeneratedContent]?)
    }

    let items: [Item]
    /// Some dialects attach reasoning signatures to tool calls rather than reasoning entries.
    let allowsReasoningReplay: Bool
    let allowsImageReplay: Bool

    // Provider snapshots can contain media outside Transcript.Segment. Only inspect replayed
    // content blocks, not tool arguments, and never rewrite signed content.
    func validateReplay(_ record: JSONObject, from source: Item, imageType: String, fileType: String) throws {
      func disallowed(_ value: JSONValue?) -> Bool {
        if let blocks = value?.arrayValue { return blocks.contains { disallowed($0) } }
        guard let type = value?["type"]?.stringValue else { return false }
        return type == fileType || (type == imageType && !allowsImageReplay)
      }
      guard disallowed(record["content"]) || disallowed(record["summary"]) else { return }
      let entry: Transcript.Entry
      switch source {
      case .reasoning(let reasoning, _, _): entry = .reasoning(reasoning)
      case .response(let response, _, _): entry = .response(response)
      case .toolCall(let call, _, _): entry = .toolCalls(.init([call]))
      }
      throw LanguageModelError.unsupportedTranscriptContent(
        .init(
          unsupportedContent: [entry],
          debugDescription: "The replayed assistant content includes a disallowed attachment.",
        )
      )
    }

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
        guard case .toolCall(let call, _, _) = item else { return nil }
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

    init(request: LanguageModelExecutorGenerationRequest) throws {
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

      self.reasoningEffort = request.contextOptions.reasoningLevel.flatMap(
        BridgedGenerationRequest.resolveReasoningEffort)

      var temperature = request.generationOptions.temperature
      var topP: Double?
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
            guard let exactSeed = Int64(exactly: rawSeed) else {
              throw RemoteModelError.incompatibleEndpoint(message: "The sampling seed must fit in Int64.")
            }
            seed = exactSeed
          }
        case .randomTopK:
          throw RemoteModelError.incompatibleEndpoint(
            message: "This adapter doesn't support top-K sampling. Omit samplingMode or use a probability threshold."
          )
        @unknown default:
          break
        }
      }
      self.sampling = Sampling(temperature: temperature, topP: topP, seed: seed)
      self.maximumResponseTokens = request.generationOptions.maximumResponseTokens
    }
  }

  private struct PreScan {
    private struct ToolKey: Hashable {
      let id: String
      let name: String
    }

    var pairedCalls: [Int: Set<Int>] = [:]
    var pairedOutputs: Set<Int> = []
    var lastPromptIndex: Int?

    init(transcript: Transcript) {
      // A transcript can reuse an ID. Match each result to one earlier call rather
      // than keeping every occurrence of an ID found anywhere in the history.
      var pending: [ToolKey: [(entry: Int, offset: Int)]] = [:]

      for (index, entry) in transcript.enumerated() {
        switch entry {
        case .prompt:
          lastPromptIndex = index
          pending.removeAll(keepingCapacity: true)
        case .toolCalls(let calls):
          for (offset, call) in calls.enumerated() {
            let key = ToolKey(id: call.id, name: call.toolName)
            pending[key, default: []].append((index, offset))
          }
        case .toolOutput(let output):
          let key = ToolKey(id: output.id, name: output.toolName)
          if let call = pending[key]?.popLast() {
            pairedCalls[call.entry, default: []].insert(call.offset)
            pairedOutputs.insert(index)
          }
        case .instructions, .response, .reasoning, .data:
          break
        @unknown default:
          break
        }
      }
    }
  }

  let instructions: String?
  let turns: [Turn]
  let schema: GenerationSchema?
  let options: Options

  init(
    _ request: LanguageModelExecutorGenerationRequest,
    attachments: AttachmentPolicy = .default,
    documentFormats: Set<InlineDocument.Format> = [.pdf],
    support: ModelSupport = .default,
    reasoningScope: ReasoningReplayScope? = .currentTurn,
    imageCache: EncodedImageCache = .shared,
  ) throws {
    self.options = try Options(request: request)
    if options.hasActiveTools { try support.require(.toolCalling, for: "tool calling") }
    if request.schema != nil { try support.require(.guidedGeneration, for: "guided generation") }
    if options.reasoningEffort != nil { try support.require(.reasoning, for: "reasoning") }

    let preScan = PreScan(transcript: request.transcript)
    var allowsReasoningReplay =
      reasoningScope == .allTurns || (reasoningScope == .currentTurn && preScan.lastPromptIndex == nil)

    var instructionParts: [String] = []
    var turns: [Turn] = []
    var pendingAssistantItems: [AssistantTurn.Item] = []
    let allowsImageReplay = support.permittedImageEncoding(for: attachments) != nil
    var attachmentEncoder = AttachmentEncoder(
      policy: attachments, documentFormats: documentFormats, support: support, imageCache: imageCache,
    )

    func flushPendingAssistant() {
      guard !pendingAssistantItems.isEmpty else { return }
      let assistant = AssistantTurn(
        items: pendingAssistantItems, allowsReasoningReplay: allowsReasoningReplay,
        allowsImageReplay: allowsImageReplay,
      )
      turns.append(.assistant(assistant))
      pendingAssistantItems.removeAll(keepingCapacity: true)
    }

    for (index, entry) in request.transcript.enumerated() {
      switch entry {
      case .instructions(let instructionsEntry):
        flushPendingAssistant()
        let text = try Self.plainText(from: instructionsEntry.segments, sourceEntry: entry)
        if !text.isEmpty {
          instructionParts.append(text)
          turns.append(.instructions(text))
        }

      case .prompt(let prompt):
        flushPendingAssistant()
        if index == preScan.lastPromptIndex { allowsReasoningReplay = reasoningScope != nil }
        let content = try attachmentEncoder.encodeContent(from: prompt.segments, sourceEntry: entry)
        turns.append(.prompt(content))

      case .reasoning(let reasoning):
        guard allowsReasoningReplay else { continue }
        let text = try Self.plainText(from: reasoning.segments, sourceEntry: entry)
        pendingAssistantItems.append(.reasoning(reasoning, plainText: text, transcriptIndex: index))

      case .response(let response):
        let text = try Self.plainText(from: response.segments, sourceEntry: entry)
        pendingAssistantItems.append(.response(response, plainText: text, transcriptIndex: index))

      case .toolCalls(let calls):
        guard let paired = preScan.pairedCalls[index] else { continue }
        // Round-wide replay data lives on the first call, even if only a later call has a result.
        var roundMetadata = calls.first?.metadata
        for (offset, call) in calls.enumerated() where paired.contains(offset) {
          pendingAssistantItems.append(.toolCall(call, transcriptIndex: index, roundMetadata: roundMetadata))
          roundMetadata = nil
        }

      case .toolOutput(let output):
        guard preScan.pairedOutputs.contains(index) else { continue }
        flushPendingAssistant()
        let content = try attachmentEncoder.encodeContent(from: output.segments, sourceEntry: entry)
        turns.append(.toolOutput(id: output.id, toolName: output.toolName, content: content))

      case .data:
        continue

      @unknown default:
        continue
      }
    }

    flushPendingAssistant()

    self.instructions = instructionParts.isEmpty ? nil : instructionParts.joined(separator: "\n\n")
    self.turns = turns
    self.schema = request.schema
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

  /// Reports whether the model's capabilities and attachment policy allow data attachments of `type`.
  @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
  static func supportsDataAttachmentType(
    _ type: UTType,
    support: ModelSupport,
    attachments: AttachmentPolicy = .default,
    documentFormats: Set<InlineDocument.Format> = [.pdf],
  ) -> Bool {
    DataInput(type, support: support, policy: attachments, documentFormats: documentFormats) != nil
  }

  private enum DataInput {
    case image(ImageEncoding)
    case document(InlineDocument.Format)
    case text

    init?(
      _ type: UTType, support: ModelSupport, policy: AttachmentPolicy,
      documentFormats: Set<InlineDocument.Format>,
    ) {
      if let types = support.dataAttachmentTypes, !types.contains(type) { return nil }
      if type.conforms(to: .image) {
        guard let encoding = support.permittedImageEncoding(for: policy), ImageEncoding.supportsInputType(type)
        else { return nil }
        self = .image(encoding)
      } else if let format = InlineDocument.Format.resolve(type, supported: documentFormats) {
        let limit = format == .pdf ? policy.pdf?.maxTotalBytes : policy.document?.maxTotalBytes
        guard let limit, limit >= format.header.count else { return nil }
        self = .document(format)
      } else if policy.text != nil, isTextFile(type) {
        self = .text
      } else {
        return nil
      }
    }
  }

  private static func isTextFile(_ type: UTType) -> Bool {
    guard !type.conforms(to: .utf16PlainText), !type.conforms(to: .utf16ExternalPlainText) else { return false }
    return type == .text || type.conforms(to: .plainText) || type.conforms(to: .delimitedText)
      || type.conforms(to: .json)
  }

  // MARK: - Private Normalization Helpers

  private static func trimmedNonEmpty(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func resolveReasoningEffort(_ requestLevel: ContextOptions.ReasoningLevel) -> String? {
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
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription:
              "Attachments aren't supported in instructions, assistant responses, or reasoning segments.",
          )
        )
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

  private struct AttachmentEncoder {
    let policy: AttachmentPolicy
    let documentFormats: Set<InlineDocument.Format>
    let support: ModelSupport
    let imageCache: EncodedImageCache
    private enum FileKind: String { case text, pdf, document }
    private var remainingBytes: [FileKind: Int] = [:]

    init(
      policy: AttachmentPolicy,
      documentFormats: Set<InlineDocument.Format>,
      support: ModelSupport,
      imageCache: EncodedImageCache,
    ) {
      self.policy = policy
      self.documentFormats = documentFormats
      self.support = support
      self.imageCache = imageCache
      remainingBytes[.pdf] = policy.pdf?.maxTotalBytes
      remainingBytes[.text] = policy.text?.maxTotalBytes
      remainingBytes[.document] = policy.document?.maxTotalBytes
    }

    mutating func encodeContent(
      from segments: [Transcript.Segment],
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
          let part = try encodeAttachment(attachmentSegment, sourceEntry: sourceEntry)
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

    private mutating func encodeAttachment(
      _ attachmentSegment: Transcript.AttachmentSegment,
      sourceEntry: Transcript.Entry,
    ) throws -> Content.Part {
      let label = BridgedGenerationRequest.trimmedNonEmpty(attachmentSegment.label)
      switch attachmentSegment.content {
      case .image(let imageAttachment):
        let encoding = try requireImageEncoding(for: sourceEntry)
        let encoded: EncodedImage
        if let fileURL = imageAttachment.url, fileURL.isFileURL {
          do {
            encoded = try imageCache.encodedImage(
              forFileURL: fileURL,
              orientation: imageAttachment.orientation,
              encoding: encoding,
            )
          } catch {
            encoded = try imageCache.encodedImage(
              forCGImage: imageAttachment.cgImage,
              orientation: imageAttachment.orientation,
              encoding: encoding,
            )
          }
        } else {
          encoded = try imageCache.encodedImage(
            forCGImage: imageAttachment.cgImage,
            orientation: imageAttachment.orientation,
            encoding: encoding,
          )
        }
        return .image(encoded, label: label)

      case .data(let dataAttachment):
        if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
          guard
            let input = DataInput(
              dataAttachment.contentType, support: support, policy: policy, documentFormats: documentFormats,
            )
          else {
            throw LanguageModelError.unsupportedTranscriptContent(
              .init(
                unsupportedContent: [sourceEntry],
                debugDescription:
                  "Unsupported or disabled data attachment type '\(dataAttachment.contentType.identifier)'.",
              )
            )
          }
          let data = dataAttachment.content
          switch input {
          case .image(let encoding):
            let encoded = try imageCache.encodedImage(forData: data, orientation: nil, encoding: encoding)
            return .image(encoded, label: label)
          case .document(let format):
            try consume(data, as: format == .pdf ? .pdf : .document, sourceEntry: sourceEntry)
            guard data.starts(with: format.header) else {
              throw LanguageModelError.unsupportedTranscriptContent(
                .init(
                  unsupportedContent: [sourceEntry],
                  debugDescription: "Invalid \(format.rawValue) attachment header.",
                )
              )
            }
            return .document(InlineDocument(format: format, data: data), label: label)
          case .text:
            try consume(data, as: .text, sourceEntry: sourceEntry)
            guard !data.contains(0), let value = String(validating: data, as: UTF8.self) else {
              throw LanguageModelError.unsupportedTranscriptContent(
                .init(
                  unsupportedContent: [sourceEntry],
                  debugDescription: "Text attachments require valid UTF-8 without NULs.",
                )
              )
            }
            return .textAttachment(value, label: label)
          }
        }
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "Data attachments require OS 27.2 or later.",
          )
        )

      @unknown default:
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "Unsupported transcript attachment kind.",
          )
        )
      }
    }

    // FoundationModels can forward tool output images even when it rejects them in prompts.
    private func requireImageEncoding(for sourceEntry: Transcript.Entry) throws -> ImageEncoding {
      guard let encoding = support.permittedImageEncoding(for: policy) else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription:
              "Image attachments require .vision in support.capabilities and a non-nil attachments.image.",
          )
        )
      }
      return encoding
    }

    private mutating func consume(_ data: Data, as kind: FileKind, sourceEntry: Transcript.Entry) throws {
      guard case .prompt = sourceEntry else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(unsupportedContent: [sourceEntry], debugDescription: "Files are only supported in user prompts.")
        )
      }
      guard !data.isEmpty else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(unsupportedContent: [sourceEntry], debugDescription: "File attachment data must not be empty.")
        )
      }
      guard let remaining = remainingBytes[kind], data.count <= remaining else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "Aggregate file size exceeds attachments.\(kind.rawValue).maxTotalBytes.",
          )
        )
      }
      remainingBytes[kind] = remaining - data.count
    }
  }
}
