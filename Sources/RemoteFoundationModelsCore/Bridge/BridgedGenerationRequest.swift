import Foundation
package import FoundationModels
package import UniformTypeIdentifiers

/// Protocol-agnostic, pre-normalized view of a `LanguageModelExecutorGenerationRequest`.
///
/// Performs a single pre-scan to pair tool calls with outputs and locate the last `.prompt` anchor,
/// prunes prior-turn reasoning and orphaned tool outputs before reading segments or encoding images,
/// coalesces consecutive assistant entries, normalizes options, and prepares retained attachments.
package struct BridgedGenerationRequest: Sendable {
  /// Ordered conversation turn ready for protocol-specific wire encoding.
  package enum Turn: Sendable {
    case instructions(String)
    case prompt(Content)
    case assistant(AssistantTurn)
    case toolOutput(id: String, toolName: String, content: Content)
  }

  /// Dialect-specific wire constraints for inline audio input attachments.
  package struct AudioInputPolicy: Sendable {
    package let supportedWireFormats: Set<ModelSupport.AudioInputFormat>
    package let requiresPCMSampleRate: Bool

    package init(
      supportedWireFormats: Set<ModelSupport.AudioInputFormat>,
      requiresPCMSampleRate: Bool,
    ) {
      self.supportedWireFormats = supportedWireFormats
      self.requiresPCMSampleRate = requiresPCMSampleRate
    }

    package static let openAIChat = AudioInputPolicy(
      supportedWireFormats: [.wav, .mp3],
      requiresPCMSampleRate: false,
    )

    package static let openAIResponses = AudioInputPolicy(
      supportedWireFormats: Set(ModelSupport.AudioInputFormat.allCases),
      requiresPCMSampleRate: true,
    )

    package static let geminiInteractions = AudioInputPolicy(
      supportedWireFormats: Set(ModelSupport.AudioInputFormat.allCases),
      requiresPCMSampleRate: false,
    )
  }

  /// Normalized multimodal content extracted from a `.prompt` or `.toolOutput` entry.
  package struct Content: Sendable, Equatable {
    /// Single ordered part within a normalized content payload.
    package enum Part: Sendable, Equatable {
      case text(String)
      case textAttachment(String, label: String?)
      case image(EncodedImage, label: String?)
      case document(InlineDocument, label: String?)
      case audio(InlineAudio, label: String?)
    }

    package let parts: [Part]
    package let hasAttachments: Bool
    package let plainText: String

    package var isEmpty: Bool {
      parts.isEmpty
    }

    package init(parts: [Part]) {
      self.parts = parts
      var hasAttachments = false
      var textParts: [String] = []
      for part in parts {
        switch part {
        case .text(let value):
          if !value.isEmpty {
            textParts.append(value)
          }
        case .textAttachment, .image, .document, .audio:
          hasAttachments = true
        }
      }
      self.hasAttachments = hasAttachments
      self.plainText = textParts.joined(separator: "\n")
    }

    /// Maps normalized content parts into wire-specific blocks, injecting any non-empty attachment
    /// label as a preceding text block and optionally emitting an empty text block when empty.
    package func mapParts<Encoded>(
      emptyTextFallback: Bool = false,
      text: (String) -> Encoded,
      image: (EncodedImage) -> Encoded,
      document: (InlineDocument) -> Encoded,
      audio: (InlineAudio) -> Encoded,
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
        case .audio(let inlineAudio, let label):
          if let label = BridgedGenerationRequest.trimmedNonEmpty(label) {
            encoded.append(text(label))
          }
          encoded.append(audio(inlineAudio))
        }
      }
      if encoded.isEmpty && emptyTextFallback {
        encoded.append(text(""))
      }
      return encoded
    }

    /// Collapses text-only content via `plainText`, or encodes multimodal content via `multimodal`.
    package func fold<Result, Encoded>(
      plainText: (String) -> Result,
      multimodal: ([Encoded]) -> Result,
      textPart: (String) -> Encoded,
      imagePart: (EncodedImage) -> Encoded,
      documentPart: (InlineDocument) -> Encoded,
      audioPart: (InlineAudio) -> Encoded,
    ) -> Result {
      guard hasAttachments else {
        return plainText(self.plainText)
      }
      return multimodal(mapParts(text: textPart, image: imagePart, document: documentPart, audio: audioPart))
    }
  }

  /// Coalesced assistant turn preserving original transcript item order and indices.
  package struct AssistantTurn: Sendable {
    /// Single retained assistant item paired with its original index in `Transcript`.
    package enum Item: Sendable {
      case reasoning(Transcript.Reasoning, plainText: String, transcriptIndex: Int)
      case response(Transcript.Response, plainText: String, transcriptIndex: Int)
      case toolCall(Transcript.ToolCall, transcriptIndex: Int, roundMetadata: [String: GeneratedContent]?)
      case data(CapturedDataEntry, transcriptIndex: Int)
    }

    package let items: [Item]
    /// Some dialects attach reasoning signatures to tool calls rather than reasoning entries.
    package let allowsReasoningReplay: Bool
    package let allowsImageReplay: Bool

    // Provider snapshots can contain media outside Transcript.Segment. Only inspect replayed
    // content blocks, not tool arguments, and never rewrite signed content.
    package func validateReplay(_ record: JSONObject, from source: Item, imageType: String, fileType: String) throws {
      func disallowed(_ value: JSONValue?) -> Bool {
        if let blocks = value?.arrayValue { return blocks.contains { disallowed($0) } }
        guard let type = value?["type"]?.stringValue else { return false }
        return type == fileType || (type == imageType && !allowsImageReplay)
      }
      guard disallowed(record["content"]) || disallowed(record["summary"]) || disallowed(record["result"]) else {
        return
      }
      var unsupported: [Transcript.Entry] = []
      switch source {
      case .reasoning(let reasoning, _, _): unsupported = [.reasoning(reasoning)]
      case .response(let response, _, _): unsupported = [.response(response)]
      case .toolCall(let call, _, _): unsupported = [.toolCalls(.init([call]))]
      case .data(let captured, _):
        #if canImport(FoundationModels, _version: 2.1.14)
          if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *),
            let type = captured.resolvedContentType
          {
            let meta = (try? GeneratedContent(json: captured.metadataJSON)) ?? GeneratedContent(properties: [:])
            unsupported = [
              .data(
                Transcript.DataEntry(id: captured.id, contentType: type, content: captured.content, metadata: meta))
            ]
          }
        #else
          _ = captured
        #endif
      }
      throw LanguageModelError.unsupportedTranscriptContent(
        .init(
          unsupportedContent: unsupported,
          debugDescription: "The replayed assistant content includes a disallowed attachment.",
        )
      )
    }

    package var joinedResponseText: String {
      items.compactMap { item -> String? in
        guard case .response(_, let plainText, _) = item, !plainText.isEmpty else {
          return nil
        }
        return plainText
      }.joined(separator: "\n")
    }

    package var reasonings: [Transcript.Reasoning] {
      items.compactMap { item -> Transcript.Reasoning? in
        guard case .reasoning(let reasoning, _, _) = item else { return nil }
        return reasoning
      }
    }

    package var toolCalls: [Transcript.ToolCall] {
      items.compactMap { item -> Transcript.ToolCall? in
        guard case .toolCall(let call, _, _) = item else { return nil }
        return call
      }
    }

    package var dataEntries: [CapturedDataEntry] {
      items.compactMap { item -> CapturedDataEntry? in
        guard case .data(let entry, _) = item else { return nil }
        return entry
      }
    }
  }

  /// Normalized generation, sampling, reasoning, and tool-calling options.
  package struct Options: Sendable {
    /// Effective tool calling choice after reconciling tool definitions and `toolCallingMode`.
    package enum ToolChoice: Sendable, Equatable {
      case none
      case allowed
      case required
    }

    /// Non-empty active tool definitions paired with their resolved non-`.none` choice.
    package struct ActiveTools: Sendable {
      package enum Choice: Sendable, Equatable {
        case allowed
        case required
      }

      package let definitions: [Transcript.ToolDefinition]
      package let choice: Choice
    }

    /// Folded sampling controls (`.greedy` folds into `temperature = 0.0` when unset).
    package struct Sampling: Sendable, Equatable {
      package let temperature: Double?
      package let topP: Double?
      package let seed: Int64?
    }

    package let effectiveTools: [Transcript.ToolDefinition]
    package let toolChoice: ToolChoice
    package let explicitToolCallingMode: GenerationOptions.ToolCallingMode.Kind?
    package let reasoningEffort: String?
    package let sampling: Sampling
    package let maximumResponseTokens: Int?

    package var hasActiveTools: Bool {
      !effectiveTools.isEmpty
    }

    package var activeTools: ActiveTools? {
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
      self.explicitToolCallingMode = mode?.kind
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

      self.reasoningEffort = try request.contextOptions.reasoningLevel.map(
        BridgedGenerationRequest.resolveReasoningEffort)

      var temperature = request.generationOptions.temperature
      if let temperature, !temperature.isFinite {
        throw RemoteModelError.invalidRequest(message: "The sampling temperature must be finite.")
      }
      var topP: Double?
      var seed: Int64?
      if let samplingMode = request.generationOptions.samplingMode {
        switch samplingMode.kind {
        case .greedy:
          if temperature == nil {
            temperature = 0.0
          }
        case .randomProbabilityThreshold(let threshold, let rawSeed):
          guard threshold.isFinite else {
            throw RemoteModelError.invalidRequest(message: "The sampling probability threshold must be finite.")
          }
          topP = threshold
          if let rawSeed {
            guard let exactSeed = Int64(exactly: rawSeed) else {
              throw RemoteModelError.invalidRequest(message: "The sampling seed must fit in Int64.")
            }
            seed = exactSeed
          }
        case .randomTopK:
          throw RemoteModelError.invalidRequest(
            message: "This adapter doesn't support top-K sampling. Omit samplingMode or use a probability threshold."
          )
        @unknown default:
          throw RemoteModelError.invalidRequest(message: "Unsupported sampling mode.")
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
        case .instructions, .response, .reasoning:
          break
        default:
          break
        }
      }
    }
  }

  package let instructions: String?
  package let turns: [Turn]
  package let schema: GenerationSchema?
  package let options: Options
  package let requestMetadata: [String: GeneratedContent]

  package init(
    _ request: LanguageModelExecutorGenerationRequest,
    imageEncoding: ImageEncoding = .default,
    supportsToolMedia: Bool = false,
    support: ModelSupport = .default,
    reasoningScope: ReasoningReplayScope? = .currentTurn,
    audioPolicy: AudioInputPolicy = .openAIResponses,
  ) throws {
    self.options = try Options(request: request)
    self.requestMetadata = request.metadata
    if options.hasActiveTools { try support.require(.toolCalling, for: "tool calling") }
    if request.schema != nil { try support.require(.guidedGeneration, for: "guided generation") }
    if options.reasoningEffort != nil { try support.require(.reasoning, for: "reasoning") }

    let preScan = PreScan(transcript: request.transcript)
    var allowsReasoningReplay =
      reasoningScope == .allTurns || (reasoningScope == .currentTurn && preScan.lastPromptIndex == nil)

    var instructionParts: [String] = []
    var turns: [Turn] = []
    var pendingAssistantItems: [AssistantTurn.Item] = []
    let attachmentEncoder = AttachmentEncoder(
      imageEncoding: imageEncoding, supportsToolMedia: supportsToolMedia, support: support,
      audioPolicy: audioPolicy,
    )

    func flushPendingAssistant() {
      guard !pendingAssistantItems.isEmpty else { return }
      let assistant = AssistantTurn(
        items: pendingAssistantItems, allowsReasoningReplay: allowsReasoningReplay,
        allowsImageReplay: support.capabilities.contains(.vision),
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

      default:
        #if canImport(FoundationModels, _version: 2.1.14)
          if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *),
            case .data(let dataEntry) = entry
          {
            pendingAssistantItems.append(.data(CapturedDataEntry(dataEntry), transcriptIndex: index))
          }
        #endif
        continue
      }
    }

    flushPendingAssistant()

    self.instructions = instructionParts.isEmpty ? nil : instructionParts.joined(separator: "\n\n")
    self.turns = turns
    self.schema = request.schema
  }

  /// Returns top-level aggregated instructions optionally followed by `extra` separated by `"\n\n"`.
  package func joinedInstructions(appending extra: String?) -> String? {
    guard let extra, !extra.isEmpty else {
      return instructions
    }
    guard let instructions, !instructions.isEmpty else {
      return extra
    }
    return "\(instructions)\n\n\(extra)"
  }

  /// Whether the declared model support allows this prompt input, before inspecting bytes.
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  package static func supportsDataAttachmentType(
    _ type: UTType,
    support: ModelSupport,
    audioPolicy: AudioInputPolicy = .openAIResponses,
  ) -> Bool {
    AttachmentKind(type, support: support, audioPolicy: audioPolicy) != nil
  }

  private enum AttachmentKind: Equatable {
    case image
    case audio(ModelSupport.AudioInputFormat)
    case document(ModelSupport.DocumentFormat)
    case text

    init?(_ type: UTType, support: ModelSupport, audioPolicy: AudioInputPolicy) {
      if type.conforms(to: .image) {
        guard support.capabilities.contains(.vision), ImageEncoding.supportsInputType(type) else { return nil }
        self = .image
      } else if let audioFormat = ModelSupport.AudioInputFormat.resolve(type, declaredIn: support.fileInputs),
        audioPolicy.supportedWireFormats.contains(audioFormat)
      {
        self = .audio(audioFormat)
      } else if let format = ModelSupport.DocumentFormat.resolve(type) {
        guard support.fileInputs.contains(.document(format)) else { return nil }
        self = .document(format)
      } else if support.fileInputs.contains(.utf8Text), isTextFile(type) {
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

  private static func resolveReasoningEffort(_ requestLevel: ContextOptions.ReasoningLevel) throws -> String {
    switch requestLevel {
    case .light:
      return "low"
    case .moderate:
      return "medium"
    case .deep:
      return "high"
    case .custom(let raw):
      guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw RemoteModelError.invalidRequest(message: "Custom reasoning effort must not be blank.")
      }
      return raw
    @unknown default:
      throw RemoteModelError.invalidRequest(message: "Unsupported reasoning level.")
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
    let imageEncoding: ImageEncoding
    let supportsToolMedia: Bool
    let support: ModelSupport
    let audioPolicy: AudioInputPolicy

    func encodeContent(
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

    private func resolve(_ type: UTType, in entry: Transcript.Entry) throws -> AttachmentKind {
      guard let kind = AttachmentKind(type, support: support, audioPolicy: audioPolicy) else {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(unsupportedContent: [entry], debugDescription: "Unsupported or undeclared attachment type.")
        )
      }
      if case .toolOutput = entry, !supportsToolMedia, kind != .text {
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(unsupportedContent: [entry], debugDescription: "This protocol only accepts text in tool results.")
        )
      }
      return kind
    }

    private func encodeAttachment(
      _ attachmentSegment: Transcript.AttachmentSegment,
      sourceEntry: Transcript.Entry,
    ) throws -> Content.Part {
      let label = BridgedGenerationRequest.trimmedNonEmpty(attachmentSegment.label)
      switch attachmentSegment.content {
      case .image(let imageAttachment):
        _ = try resolve(.image, in: sourceEntry)
        let encoded: EncodedImage
        if let fileURL = imageAttachment.url, fileURL.isFileURL {
          do {
            encoded = try imageEncoding.encode(
              fileURL: fileURL,
              orientation: imageAttachment.orientation,
            )
          } catch {
            encoded = try imageEncoding.encode(
              cgImage: imageAttachment.cgImage,
              orientation: imageAttachment.orientation,
            )
          }
        } else {
          encoded = try imageEncoding.encode(
            cgImage: imageAttachment.cgImage,
            orientation: imageAttachment.orientation,
          )
        }
        return .image(encoded, label: label)

      default:
        #if canImport(FoundationModels, _version: 2.1.14)
          if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *),
            case .data(let dataAttachment) = attachmentSegment.content
          {
            let kind = try resolve(dataAttachment.contentType, in: sourceEntry)
            let data = dataAttachment.content
            switch kind {
            case .image:
              let encoded = try imageEncoding.encode(imageData: data)
              return .image(encoded, label: label)
            case .audio(let format):
              guard format.hasValidHeader(data) else {
                throw LanguageModelError.unsupportedTranscriptContent(
                  .init(
                    unsupportedContent: [sourceEntry],
                    debugDescription: "Invalid \(format.rawValue) audio attachment header or alignment.",
                  )
                )
              }
              let meta = try? JSONObject.parse(dataAttachment.metadata.jsonString)
              let sampleRate = meta?["sampleRate"]?.intValue
              if let sampleRate, sampleRate <= 0 {
                throw LanguageModelError.unsupportedTranscriptContent(
                  .init(
                    unsupportedContent: [sourceEntry],
                    debugDescription: "Audio sampleRate must be positive.",
                  )
                )
              }
              if format == .linearPCM {
                if let channels = meta?["channels"]?.intValue, channels != 1 {
                  throw LanguageModelError.unsupportedTranscriptContent(
                    .init(
                      unsupportedContent: [sourceEntry],
                      debugDescription: "Linear PCM audio input must be mono (1 channel).",
                    )
                  )
                }
                if let bitsPerSample = meta?["bitsPerSample"]?.intValue, bitsPerSample != 16 {
                  throw LanguageModelError.unsupportedTranscriptContent(
                    .init(
                      unsupportedContent: [sourceEntry],
                      debugDescription: "Linear PCM audio input must be signed 16-bit.",
                    )
                  )
                }
                if audioPolicy.requiresPCMSampleRate {
                  guard let sampleRate, (8_000...48_000).contains(sampleRate) else {
                    throw LanguageModelError.unsupportedTranscriptContent(
                      .init(
                        unsupportedContent: [sourceEntry],
                        debugDescription: "Linear PCM audio input requires a sampleRate between 8000 and 48000 Hz.",
                      )
                    )
                  }
                }
              }
              return .audio(InlineAudio(format: format, data: data, sampleRate: sampleRate), label: label)
            case .document(let format):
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
              guard !data.isEmpty, !data.contains(0), let value = String(validating: data, as: UTF8.self) else {
                throw LanguageModelError.unsupportedTranscriptContent(
                  .init(
                    unsupportedContent: [sourceEntry],
                    debugDescription: "Text attachments require nonempty UTF-8 without NULs.",
                  )
                )
              }
              return .textAttachment(value, label: label)
            }
          }
        #endif
        throw LanguageModelError.unsupportedTranscriptContent(
          .init(
            unsupportedContent: [sourceEntry],
            debugDescription: "Unsupported transcript attachment kind.",
          )
        )
      }
    }
  }
}
