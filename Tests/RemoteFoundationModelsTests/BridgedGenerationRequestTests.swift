import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import RemoteFoundationModels

@Generable
private struct SampleBridgeToolArgs {
  var query: String
}

@Suite("BridgedGenerationRequest")
struct BridgedGenerationRequestTests {
  // MARK: - Helpers

  private func makeRequest(
    entries: [Transcript.Entry],
    tools: [Transcript.ToolDefinition] = [],
    schema: GenerationSchema? = nil,
    generationOptions: GenerationOptions = GenerationOptions(),
    contextOptions: ContextOptions = ContextOptions(),
  ) -> LanguageModelExecutorGenerationRequest {
    LanguageModelExecutorGenerationRequest(
      id: UUID(),
      transcript: Transcript(entries: entries),
      enabledTools: tools,
      schema: schema,
      generationOptions: generationOptions,
      contextOptions: contextOptions,
      metadata: [:],
    )
  }

  private func makeToolDefinition(name: String = "lookup") -> Transcript.ToolDefinition {
    Transcript.ToolDefinition(
      name: name,
      description: "Looks up data",
      parameters: SampleBridgeToolArgs.generationSchema,
    )
  }

  private func makeCGImage(width: Int, height: Int, red: CGFloat = 0.2) throws -> CGImage {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let ctx = try #require(
      CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
      ))
    ctx.setFillColor(red: red, green: 0.7, blue: 0.3, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(ctx.makeImage())
  }

  private func makePNGData(width: Int, height: Int) throws -> Data {
    let cg = try makeCGImage(width: width, height: height)
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, cg, nil)
    #expect(CGImageDestinationFinalize(dest))
    return data as Data
  }

  // MARK: - Tool Pairing & Filter-Before-Encode

  @Test("Filters orphaned tool calls and outputs before encoding images so hasImageAttachments stays clean")
  func filtersOrphanedToolsWithoutPollutingHasImageAttachments() throws {
    let pairedArgs = try GeneratedContent(json: #"{"query":"coffee"}"#)
    let orphanArgs = try GeneratedContent(json: #"{"query":"orphan"}"#)
    let orphanImage = try makeCGImage(width: 64, height: 64)
    let cache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)

    var orphanOutputSegments: [Transcript.Segment] = [
      .text(.init(content: "stale")),
      .attachment(Transcript.AttachmentSegment(content: .image(Transcript.ImageAttachment(orphanImage)))),
    ]
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        // Also verify an invalid non-image DataAttachment inside an orphaned output is never inspected.
        orphanOutputSegments.append(
          .attachment(
            Transcript.AttachmentSegment(
              content: .data(Transcript.DataAttachment(contentType: .pdf, content: Data("%PDF-1.4".utf8)))
            )
          )
        )
      }
    #endif

    let request = makeRequest(entries: [
      .prompt(Transcript.Prompt(segments: [.text(.init(content: "Run lookup"))])),
      .toolCalls(
        Transcript.ToolCalls([
          Transcript.ToolCall(id: "call_paired", toolName: "lookup", arguments: pairedArgs),
          Transcript.ToolCall(id: "call_orphan", toolName: "lookup", arguments: orphanArgs),
        ])
      ),
      .toolOutput(
        Transcript.ToolOutput(
          id: "call_paired",
          toolName: "lookup",
          segments: [.text(.init(content: "ok"))],
        )
      ),
      .toolOutput(
        Transcript.ToolOutput(
          id: "output_orphan",
          toolName: "lookup",
          segments: orphanOutputSegments,
        )
      ),
      .toolCalls(
        Transcript.ToolCalls([
          Transcript.ToolCall(id: "call_only_orphan", toolName: "lookup", arguments: orphanArgs)
        ])
      ),
    ])

    let bridged = try BridgedGenerationRequest(request, imageCache: cache)
    #expect(bridged.hasImageAttachments == false)
    #expect(bridged.hasPDFAttachments == false)
    #expect(cache.entryCount == 0)
    #expect(bridged.turns.count == 3)

    // Orphaned toolOutput PDF is also skipped cleanly when opt-in pdfAttachments is enabled.
    let bridgedWithPDFEnabled = try BridgedGenerationRequest(
      request,
      pdfAttachments: .default,
      imageCache: cache,
    )
    #expect(bridgedWithPDFEnabled.hasImageAttachments == false)
    #expect(bridgedWithPDFEnabled.hasPDFAttachments == false)
    #expect(bridgedWithPDFEnabled.turns.count == 3)

    guard case .prompt(let promptContent) = bridged.turns[0] else {
      Issue.record("Expected prompt turn at index 0")
      return
    }
    #expect(promptContent.plainText == "Run lookup")

    guard case .assistant(let assistantTurn) = bridged.turns[1] else {
      Issue.record("Expected assistant turn at index 1")
      return
    }
    #expect(assistantTurn.toolCalls.map(\.id) == ["call_paired"])
    #expect(assistantTurn.items.count == 1)

    guard case .toolOutput(let id, let toolName, let outputContent) = bridged.turns[2] else {
      Issue.record("Expected paired toolOutput turn at index 2")
      return
    }
    #expect(id == "call_paired")
    #expect(toolName == "lookup")
    #expect(outputContent.plainText == "ok")
    #expect(outputContent.hasImages == false)

    // Conversely, a paired toolOutput with an image attachment DOES encode and set hasImageAttachments.
    let pairedImageCache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
    let pairedStructured = try GeneratedContent(json: #"{"ok":true}"#)
    let pairedImageRequest = makeRequest(entries: [
      .prompt(Transcript.Prompt(segments: [.text(.init(content: "Inspect"))])),
      .toolCalls(
        Transcript.ToolCalls([
          Transcript.ToolCall(id: "call_img", toolName: "screenshot", arguments: pairedArgs)
        ])
      ),
      .toolOutput(
        Transcript.ToolOutput(
          id: "call_img",
          toolName: "screenshot",
          segments: [
            .structure(.init(schemaName: "Status", content: pairedStructured)),
            .attachment(
              Transcript.AttachmentSegment(
                content: .image(Transcript.ImageAttachment(orphanImage)),
                label: "  Tool capture  ",
              )
            ),
          ],
        )
      ),
    ])
    let bridgedWithToolImage = try BridgedGenerationRequest(pairedImageRequest, imageCache: pairedImageCache)
    #expect(bridgedWithToolImage.hasImageAttachments == true)
    #expect(pairedImageCache.entryCount == 1)
    guard case .toolOutput(let imgOutID, let imgToolName, let imgOutContent) = bridgedWithToolImage.turns[2] else {
      Issue.record("Expected paired multimodal toolOutput turn")
      return
    }
    #expect(imgOutID == "call_img")
    #expect(imgToolName == "screenshot")
    #expect(imgOutContent.hasImages == true)
    #expect(imgOutContent.plainText == pairedStructured.jsonString)
    if case .image(_, let toolLabel) = imgOutContent.parts.last {
      #expect(toolLabel == "Tool capture")
    } else {
      Issue.record("Expected trailing image part in toolOutput")
    }
  }

  // MARK: - Reasoning Pruning

  @Test("Prunes prior-turn reasoning anchored on empty prompt while preserving active tool-loop reasoning")
  func prunesPriorTurnReasoningWithEmptyPromptAnchor() throws {
    let callArgs = try GeneratedContent(json: #"{"query":"status"}"#)
    let signature = Data("sig-bytes".utf8)
    let entries: [Transcript.Entry] = [
      .prompt(Transcript.Prompt(segments: [.text(.init(content: "Turn 1"))])),
      .reasoning(Transcript.Reasoning(segments: [.text(.init(content: "Prior thought"))])),
      .response(Transcript.Response(segments: [.text(.init(content: "Answer 1"))])),
      // Empty prompt still serves as lastPromptIndex anchor and is retained as an empty .prompt turn.
      .prompt(Transcript.Prompt(segments: [])),
      .reasoning(Transcript.Reasoning(segments: [], signature: signature)),
      .toolCalls(Transcript.ToolCalls([Transcript.ToolCall(id: "c1", toolName: "lookup", arguments: callArgs)])),
      .toolOutput(Transcript.ToolOutput(id: "c1", toolName: "lookup", segments: [.text(.init(content: "done"))])),
      .reasoning(Transcript.Reasoning(segments: [.text(.init(content: "Post-tool thought"))])),
      .response(Transcript.Response(segments: [.text(.init(content: "Final"))])),
    ]

    let pruned = try BridgedGenerationRequest(
      makeRequest(entries: entries),
      replaysPriorTurnReasoning: false,
    )
    #expect(pruned.turns.count == 6)

    // Turn 1 assistant should have no prior-turn reasoning, only response.
    guard case .assistant(let turn1Assistant) = pruned.turns[1] else {
      Issue.record("Expected turn 1 assistant")
      return
    }
    #expect(turn1Assistant.reasonings.isEmpty)
    #expect(turn1Assistant.joinedResponseText == "Answer 1")

    // Empty prompt retained with isEmpty == true.
    guard case .prompt(let emptyPrompt) = pruned.turns[2] else {
      Issue.record("Expected empty prompt turn")
      return
    }
    #expect(emptyPrompt.isEmpty)
    #expect(emptyPrompt.plainText.isEmpty)

    // Active tool loop retains pure-signature reasoning and tool call with original transcript indices.
    guard case .assistant(let activeLoopAssistant) = pruned.turns[3] else {
      Issue.record("Expected active tool-loop assistant")
      return
    }
    #expect(activeLoopAssistant.reasonings.count == 1)
    #expect(activeLoopAssistant.reasonings[0].signature == signature)
    #expect(activeLoopAssistant.toolCalls.map(\.id) == ["c1"])
    if case .reasoning(_, let plainText, let index) = activeLoopAssistant.items[0] {
      #expect(plainText.isEmpty)
      #expect(index == 4)
    } else {
      Issue.record("Expected reasoning item at index 0 of active tool-loop turn")
    }

    // Post-tool reasoning is also after lastPromptIndex and therefore retained.
    guard case .assistant(let finalAssistant) = pruned.turns[5] else {
      Issue.record("Expected final assistant turn")
      return
    }
    #expect(finalAssistant.reasonings.count == 1)
    #expect(finalAssistant.joinedResponseText == "Final")

    // With replaysPriorTurnReasoning == true, prior-turn reasoning is preserved too.
    let replayed = try BridgedGenerationRequest(
      makeRequest(entries: entries),
      replaysPriorTurnReasoning: true,
    )
    guard case .assistant(let replayedTurn1) = replayed.turns[1] else {
      Issue.record("Expected turn 1 assistant when replaying prior reasoning")
      return
    }
    #expect(replayedTurn1.reasonings.count == 1)
    if case .reasoning(_, let text, let index) = replayedTurn1.items[0] {
      #expect(text == "Prior thought")
      #expect(index == 1)
    } else {
      Issue.record("Expected prior reasoning item")
    }
  }

  @Test("Retains reasoning when transcript has no prompt entry")
  func retainsReasoningWithoutPromptAnchor() throws {
    let request = makeRequest(entries: [
      .reasoning(Transcript.Reasoning(segments: [.text(.init(content: "Standalone thought"))])),
      .response(Transcript.Response(segments: [.text(.init(content: "Standalone response"))])),
    ])

    let bridged = try BridgedGenerationRequest(request, replaysPriorTurnReasoning: false)
    guard case .assistant(let assistant) = bridged.turns.first else {
      Issue.record("Expected single assistant turn")
      return
    }
    #expect(assistant.reasonings.count == 1)
    #expect(assistant.joinedResponseText == "Standalone response")
  }

  // MARK: - Instructions Aggregation, Flushing, and Rejection

  @Test(
    "Aggregates instructions, preserves in-stream position, flushes assistant turns, and supports joinedInstructions")
  func instructionsFlushAssistantTurnsAndAggregateTopLevel() throws {
    let structured = try GeneratedContent(json: #"{"rule":"concise"}"#)
    let request = makeRequest(entries: [
      .instructions(
        Transcript.Instructions(
          segments: [
            .text(.init(content: "System A")),
            .structure(.init(schemaName: "Rule", content: structured)),
          ],
          toolDefinitions: [],
        )
      ),
      .prompt(Transcript.Prompt(segments: [.text(.init(content: "Hi"))])),
      .response(Transcript.Response(segments: [.text(.init(content: "First"))])),
      .instructions(Transcript.Instructions(segments: [.text(.init(content: "System B"))], toolDefinitions: [])),
      .response(Transcript.Response(segments: [.text(.init(content: "Second"))])),
      // Empty instructions still flush the pending assistant turn without emitting an empty turn.
      .instructions(Transcript.Instructions(segments: [.text(.init(content: ""))], toolDefinitions: [])),
      .response(Transcript.Response(segments: [.text(.init(content: "Third"))])),
    ])

    let bridged = try BridgedGenerationRequest(request)
    let expectedFirstInstruction = "System A\n\(structured.jsonString)"
    #expect(bridged.instructions == "\(expectedFirstInstruction)\n\nSystem B")
    #expect(bridged.joinedInstructions(appending: nil) == bridged.instructions)
    #expect(bridged.joinedInstructions(appending: "") == bridged.instructions)
    #expect(
      bridged.joinedInstructions(appending: "JSON only") == "\(expectedFirstInstruction)\n\nSystem B\n\nJSON only")

    #expect(bridged.turns.count == 6)
    if case .instructions(let first) = bridged.turns[0] {
      #expect(first == expectedFirstInstruction)
    } else {
      Issue.record("Expected .instructions at index 0")
    }
    if case .assistant(let a1) = bridged.turns[2] {
      #expect(a1.joinedResponseText == "First")
    } else {
      Issue.record("Expected flushed assistant turn before mid-stream instructions")
    }
    if case .instructions(let second) = bridged.turns[3] {
      #expect(second == "System B")
    } else {
      Issue.record("Expected in-stream .instructions at index 3")
    }
    if case .assistant(let a2) = bridged.turns[4] {
      #expect(a2.joinedResponseText == "Second")
    } else {
      Issue.record("Expected assistant turn after mid-stream instructions")
    }
    if case .assistant(let a3) = bridged.turns[5] {
      #expect(a3.joinedResponseText == "Third")
    } else {
      Issue.record("Expected separate assistant turn after empty instructions flush")
    }

    // Also verify joinedInstructions when base instructions are nil.
    let noInstructions = try BridgedGenerationRequest(
      makeRequest(entries: [.prompt(Transcript.Prompt(segments: [.text(.init(content: "Hello"))]))])
    )
    #expect(noInstructions.instructions == nil)
    #expect(noInstructions.joinedInstructions(appending: nil) == nil)
    #expect(noInstructions.joinedInstructions(appending: "") == nil)
    #expect(noInstructions.joinedInstructions(appending: "Extra") == "Extra")
  }

  @Test("Rejects attachments inside Transcript.Instructions with unsupportedTranscriptContent")
  func rejectsAttachmentsInInstructions() throws {
    let cg = try makeCGImage(width: 32, height: 32)
    let instructionsEntry = Transcript.Entry.instructions(
      Transcript.Instructions(
        segments: [
          .text(.init(content: "System text")),
          .attachment(Transcript.AttachmentSegment(content: .image(Transcript.ImageAttachment(cg)))),
        ],
        toolDefinitions: [],
      )
    )
    let request = makeRequest(entries: [instructionsEntry])

    do {
      _ = try BridgedGenerationRequest(request)
      Issue.record("Expected LanguageModelError.unsupportedTranscriptContent")
    } catch let error as LanguageModelError {
      guard case .unsupportedTranscriptContent(let details) = error else {
        Issue.record("Expected unsupportedTranscriptContent, got \(error)")
        return
      }
      #expect(details.unsupportedContent.count == 1)
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
  }

  // MARK: - Assistant Turn Coalescing & OS 27.2 .data Entry

  #if canImport(FoundationModels, _version: 2.1.14)
    @Test("Silently skips OS 27.2 .data entries without breaking consecutive assistant turns")
    func skipsDataEntryWithoutBreakingAssistantTurn() throws {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        return
      }
      let dataEntry = Transcript.DataEntry(contentType: .plainText, content: Data("generated".utf8))
      let request = makeRequest(entries: [
        .prompt(Transcript.Prompt(segments: [.text(.init(content: "Go"))])),
        .reasoning(Transcript.Reasoning(segments: [.text(.init(content: "Step 1"))])),
        .data(dataEntry),
        .response(Transcript.Response(segments: [.text(.init(content: "Part 1"))])),
        .response(Transcript.Response(segments: [])),
        .response(Transcript.Response(segments: [.text(.init(content: "Part 2"))])),
      ])

      let bridged = try BridgedGenerationRequest(request)
      #expect(bridged.turns.count == 2)
      guard case .assistant(let assistant) = bridged.turns[1] else {
        Issue.record("Expected coalesced assistant turn")
        return
      }
      #expect(assistant.items.count == 4)
      #expect(assistant.reasonings.count == 1)
      #expect(assistant.joinedResponseText == "Part 1\nPart 2")
      if case .reasoning(_, _, let reasoningIdx) = assistant.items[0],
        case .response(_, _, let responseIdx) = assistant.items[1]
      {
        #expect(reasoningIdx == 1)
        #expect(responseIdx == 3)
      } else {
        Issue.record("Unexpected item order inside coalesced assistant turn")
      }
    }
  #endif

  // MARK: - Options Normalization

  @Test("Normalizes reasoningEffort: explicit whitespace .custom does not fall back to defaultReasoningEffort")
  func normalizesReasoningEffortAndFallback() {
    let cases: [(ContextOptions.ReasoningLevel?, String?, String?)] = [
      (.light, "high", "low"),
      (.moderate, "low", "medium"),
      (.deep, "low", "high"),
      (.custom("  minimal \n\t "), "high", "minimal"),
      (.custom("   \n "), "high", nil),
      (.custom(""), "high", nil),
      (nil, "  high  ", "high"),
      (nil, "   \t ", nil),
      (nil, nil, nil),
    ]

    for (level, defaultEffort, expected) in cases {
      let req = makeRequest(entries: [], contextOptions: ContextOptions(reasoningLevel: level))
      let options = BridgedGenerationRequest.Options(request: req, defaultReasoningEffort: defaultEffort)
      #expect(options.reasoningEffort == expected)
    }
  }

  @Test("Normalizes tool choices, activeTools, sampling folding, maximumResponseTokens, and schema")
  func normalizesToolsSamplingAndSchema() throws {
    let tool = makeToolDefinition()

    // Empty tools -> .none even when mode is .required.
    let noToolsReq = makeRequest(
      entries: [],
      tools: [],
      generationOptions: GenerationOptions(toolCallingMode: .required),
    )
    let noToolsOpts = BridgedGenerationRequest.Options(request: noToolsReq)
    #expect(noToolsOpts.toolChoice == .none)
    #expect(noToolsOpts.hasActiveTools == false)
    #expect(noToolsOpts.activeTools == nil)

    // Tools + .disallowed -> .none.
    let disallowedReq = makeRequest(
      entries: [],
      tools: [tool],
      generationOptions: GenerationOptions(toolCallingMode: .disallowed),
    )
    let disallowedOpts = BridgedGenerationRequest.Options(request: disallowedReq)
    #expect(disallowedOpts.effectiveTools.isEmpty)
    #expect(disallowedOpts.toolChoice == .none)
    #expect(disallowedOpts.hasActiveTools == false)
    #expect(disallowedOpts.activeTools == nil)

    // Tools + nil mode -> .allowed.
    let defaultModeReq = makeRequest(entries: [], tools: [tool])
    let defaultModeOpts = BridgedGenerationRequest.Options(request: defaultModeReq)
    #expect(defaultModeOpts.toolChoice == .allowed)
    #expect(defaultModeOpts.hasActiveTools == true)
    #expect(defaultModeOpts.activeTools?.choice == .allowed)
    #expect(defaultModeOpts.activeTools?.definitions.map(\.name) == ["lookup"])

    // Tools + .required -> .required.
    let requiredReq = makeRequest(
      entries: [],
      tools: [tool],
      schema: SampleBridgeToolArgs.generationSchema,
      generationOptions: GenerationOptions(
        samplingMode: .greedy,
        temperature: nil,
        maximumResponseTokens: 512,
        toolCallingMode: .required,
      ),
    )
    let bridgedRequired = try BridgedGenerationRequest(requiredReq)
    #expect(bridgedRequired.schema != nil)
    #expect(bridgedRequired.options.toolChoice == .required)
    #expect(bridgedRequired.options.activeTools?.choice == .required)
    #expect(bridgedRequired.options.maximumResponseTokens == 512)
    #expect(
      bridgedRequired.options.sampling
        == BridgedGenerationRequest.Options.Sampling(temperature: 0.0, topP: nil, topK: nil, seed: nil)
    )

    // Explicit temperature wins over .greedy folding.
    let explicitTempOpts = BridgedGenerationRequest.Options(
      request: makeRequest(
        entries: [],
        generationOptions: GenerationOptions(samplingMode: .greedy, temperature: 0.65),
      )
    )
    #expect(explicitTempOpts.sampling.temperature == 0.65)

    // Probability threshold + seed.
    let topPOpts = BridgedGenerationRequest.Options(
      request: makeRequest(
        entries: [],
        generationOptions: GenerationOptions(
          samplingMode: .random(probabilityThreshold: 0.9, seed: 42),
          temperature: 0.7,
        ),
      )
    )
    #expect(
      topPOpts.sampling
        == BridgedGenerationRequest.Options.Sampling(temperature: 0.7, topP: 0.9, topK: nil, seed: 42)
    )

    // Top-K + UInt64.max seed clamps safely to Int64.max.
    let topKOpts = BridgedGenerationRequest.Options(
      request: makeRequest(
        entries: [],
        generationOptions: GenerationOptions(
          samplingMode: .random(top: 40, seed: UInt64.max)
        ),
      )
    )
    #expect(
      topKOpts.sampling
        == BridgedGenerationRequest.Options.Sampling(temperature: nil, topP: nil, topK: 40, seed: Int64.max)
    )
  }

  // MARK: - Image Encoding, Label Normalization, mapParts/fold, and Cache Isolation

  @Test("Encodes image attachments, trims labels, supports mapParts/fold, and isolates injected EncodedImageCache")
  func encodesImagesTrimsLabelsMapsPartsAndIsolatesCache() throws {
    let cg1 = try makeCGImage(width: 200, height: 100, red: 0.2)
    let cg2 = try makeCGImage(width: 100, height: 100, red: 0.8)
    let cacheA = EncodedImageCache(maxBytes: 2_000_000, maxEntries: 8)
    let cacheB = EncodedImageCache(maxBytes: 2_000_000, maxEntries: 8)

    let request = makeRequest(entries: [
      .prompt(
        Transcript.Prompt(segments: [
          .text(.init(content: "Describe these")),
          .attachment(
            Transcript.AttachmentSegment(
              content: .image(Transcript.ImageAttachment(cg1)),
              label: "  Receipt photo \n ",
            )
          ),
          .attachment(
            Transcript.AttachmentSegment(
              content: .image(Transcript.ImageAttachment(cg2)),
              label: "   \t\n ",
            )
          ),
        ])
      ),
      .prompt(
        Transcript.Prompt(segments: [
          .text(.init(content: "Line 1")),
          .text(.init(content: "")),
          .text(.init(content: "Line 2")),
        ])
      ),
      .prompt(Transcript.Prompt(segments: [])),
    ])

    let encoding = ImageEncoding(format: .jpeg(quality: 0.8), maxLongEdge: 120)
    let bridged = try BridgedGenerationRequest(request, imageEncoding: encoding, imageCache: cacheA)

    #expect(bridged.hasImageAttachments == true)
    #expect(cacheA.entryCount == 2)
    #expect(cacheB.entryCount == 0)

    guard case .prompt(let multiContent) = bridged.turns[0] else {
      Issue.record("Expected multimodal prompt at index 0")
      return
    }
    #expect(multiContent.hasImages == true)
    #expect(multiContent.plainText == "Describe these")
    #expect(multiContent.parts.count == 3)

    if case .image(let encoded1, let label1) = multiContent.parts[1] {
      #expect(label1 == "Receipt photo")
      #expect(encoded1.mimeType == "image/jpeg")
      #expect(encoded1.pixelWidth == 120)
      #expect(encoded1.pixelHeight == 60)
    } else {
      Issue.record("Expected first image part")
    }

    if case .image(let encoded2, let label2) = multiContent.parts[2] {
      #expect(label2 == nil)
      #expect(encoded2.pixelWidth == 100)
      #expect(encoded2.pixelHeight == 100)
    } else {
      Issue.record("Expected second image part with nil normalized label")
    }

    // mapParts injects trimmed label before image1 and omits label for image2.
    let mapped = multiContent.mapParts(
      text: { "T:\($0)" },
      image: { "I:\($0.pixelWidth)x\($0.pixelHeight)" },
      pdf: { "P:\($0.count)" },
    )
    #expect(mapped == ["T:Describe these", "T:Receipt photo", "I:120x60", "I:100x100"])

    // fold selects multimodal branch when images are present.
    let foldedMulti = multiContent.fold(
      plainText: { "PLAIN:\($0)" },
      multimodal: { "MULTI:\($0.joined(separator: ","))" },
      textPart: { "t(\($0))" },
      imagePart: { "img(\($0.pixelWidth))" },
      pdfPart: { "pdf(\($0.count))" },
    )
    #expect(foldedMulti == "MULTI:t(Describe these),t(Receipt photo),img(120),img(100)")

    // Text-only prompt selects plainText branch in fold.
    guard case .prompt(let textContent) = bridged.turns[1] else {
      Issue.record("Expected text-only prompt at index 1")
      return
    }
    #expect(textContent.hasImages == false)
    #expect(textContent.hasPDFs == false)
    #expect(textContent.plainText == "Line 1\nLine 2")
    let foldedText = textContent.fold(
      plainText: { "PLAIN:\($0)" },
      multimodal: { _ in "UNEXPECTED" },
      textPart: { $0 },
      imagePart: { $0.mimeType },
      pdfPart: { "pdf:\($0.count)" },
    )
    #expect(foldedText == "PLAIN:Line 1\nLine 2")

    // Empty prompt mapParts respects emptyTextFallback.
    guard case .prompt(let emptyContent) = bridged.turns[2] else {
      Issue.record("Expected empty prompt at index 2")
      return
    }
    #expect(emptyContent.isEmpty == true)
    #expect(
      emptyContent.mapParts(
        emptyTextFallback: false,
        text: { $0 },
        image: { $0.mimeType },
        pdf: { "\($0.count)" },
      ).isEmpty)
    #expect(
      emptyContent.mapParts(
        emptyTextFallback: true,
        text: { $0 },
        image: { $0.mimeType },
        pdf: { "\($0.count)" },
      ) == [""])
  }

  @Test("File-URL ImageAttachment with EXIF .right rotates once to upright dimensions")
  func fileURLAttachmentWithEXIFRightRotatesOnce() throws {
    let rawCG = try makeCGImage(width: 40, height: 20)
    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("rfm-bridged-exif-\(UUID().uuidString).jpg")
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let dest = try #require(
      CGImageDestinationCreateWithURL(
        fileURL as CFURL,
        UTType.jpeg.identifier as CFString,
        1,
        nil,
      ))
    CGImageDestinationAddImage(
      dest,
      rawCG,
      [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue] as CFDictionary,
    )
    #expect(CGImageDestinationFinalize(dest))

    let cache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
    let isolatedCache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
    let encoding = ImageEncoding(format: .jpeg(quality: 0.9), maxLongEdge: 512)

    let rotatedRequest = makeRequest(entries: [
      .prompt(
        Transcript.Prompt(segments: [
          .attachment(
            Transcript.AttachmentSegment(
              content: .image(Transcript.ImageAttachment(imageURL: fileURL)),
              label: "Rotated receipt",
            )
          )
        ])
      )
    ])
    let rotatedBridged = try BridgedGenerationRequest(rotatedRequest, imageEncoding: encoding, imageCache: cache)
    #expect(cache.entryCount == 1)
    #expect(isolatedCache.entryCount == 0)

    // Repeated bridge with the same file URL reuses the injected cache without inserting a second entry.
    let repeatedRotated = try BridgedGenerationRequest(rotatedRequest, imageEncoding: encoding, imageCache: cache)
    #expect(cache.entryCount == 1)
    #expect(isolatedCache.entryCount == 0)

    guard case .prompt(let rotatedContent) = rotatedBridged.turns.first,
      case .image(let rotatedImage, let label) = rotatedContent.parts.first,
      case .prompt(let repeatedContent) = repeatedRotated.turns.first,
      case .image(let repeatedImage, _) = repeatedContent.parts.first
    else {
      Issue.record("Expected rotated image part")
      return
    }
    #expect(label == "Rotated receipt")
    #expect(rotatedImage.pixelWidth == 20)
    #expect(rotatedImage.pixelHeight == 40)
    #expect(repeatedImage == rotatedImage)

    let upRequest = makeRequest(entries: [
      .prompt(
        Transcript.Prompt(segments: [
          .attachment(
            Transcript.AttachmentSegment(
              content: .image(Transcript.ImageAttachment(imageURL: fileURL, orientation: .up))
            )
          )
        ])
      )
    ])
    let upBridged = try BridgedGenerationRequest(upRequest, imageEncoding: encoding, imageCache: cache)
    guard case .prompt(let upContent) = upBridged.turns.first,
      case .image(let upImage, _) = upContent.parts.first
    else {
      Issue.record("Expected explicit .up image part")
      return
    }
    #expect(upImage.pixelWidth == 40)
    #expect(upImage.pixelHeight == 20)
  }

  // MARK: - OS 27.2 DataAttachment & supportsDataAttachmentType

  #if canImport(FoundationModels, _version: 2.1.14)
    @Test(
      "Encodes OS 27.2 image DataAttachment, rejects non-image DataAttachment, and checks supportsDataAttachmentType")
    func handles27_2DataAttachmentsAndSupportsType() throws {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        return
      }

      let visionCaps = LanguageModelCapabilities([.vision, .toolCalling])
      let textOnlyCaps = LanguageModelCapabilities([.toolCalling, .reasoning])
      #expect(BridgedGenerationRequest.supportsDataAttachmentType(.png, capabilities: visionCaps) == true)
      #expect(BridgedGenerationRequest.supportsDataAttachmentType(.jpeg, capabilities: visionCaps) == true)
      #expect(BridgedGenerationRequest.supportsDataAttachmentType(.pdf, capabilities: visionCaps) == false)
      #expect(BridgedGenerationRequest.supportsDataAttachmentType(.plainText, capabilities: visionCaps) == false)
      #expect(BridgedGenerationRequest.supportsDataAttachmentType(.png, capabilities: textOnlyCaps) == false)

      let pngData = try makePNGData(width: 64, height: 48)
      let cache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
      let untouchedCache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
      let imageRequest = makeRequest(entries: [
        .prompt(
          Transcript.Prompt(segments: [
            .attachment(
              Transcript.AttachmentSegment(
                content: .data(Transcript.DataAttachment(contentType: .png, content: pngData)),
                label: "  PNG receipt  ",
              )
            )
          ])
        )
      ])
      let bridged = try BridgedGenerationRequest(imageRequest, imageCache: cache)
      let bridgedRepeat = try BridgedGenerationRequest(imageRequest, imageCache: cache)
      #expect(bridged.hasImageAttachments == true)
      #expect(cache.entryCount == 1)
      #expect(untouchedCache.entryCount == 0)
      guard case .prompt(let content) = bridged.turns.first,
        case .image(let encoded, let label) = content.parts.first,
        case .prompt(let repeatContent) = bridgedRepeat.turns.first,
        case .image(let repeatEncoded, _) = repeatContent.parts.first
      else {
        Issue.record("Expected encoded DataAttachment image")
        return
      }
      #expect(label == "PNG receipt")
      #expect(encoded.mimeType == "image/jpeg")
      #expect(encoded.pixelWidth == 64)
      #expect(encoded.pixelHeight == 48)
      #expect(repeatEncoded == encoded)

      let pdfRequest = makeRequest(entries: [
        .prompt(
          Transcript.Prompt(segments: [
            .attachment(
              Transcript.AttachmentSegment(
                content: .data(Transcript.DataAttachment(contentType: .pdf, content: Data("%PDF-1.4".utf8)))
              )
            )
          ])
        )
      ])
      do {
        _ = try BridgedGenerationRequest(pdfRequest, imageCache: cache)
        Issue.record("Expected LanguageModelError.unsupportedTranscriptContent for PDF attachment")
      } catch let error as LanguageModelError {
        if case .unsupportedTranscriptContent(let details) = error {
          #expect(details.unsupportedContent.count == 1)
        } else {
          Issue.record("Expected unsupportedTranscriptContent, got \(error)")
        }
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
    }

    @Test("Validates and bridges opt-in OS 27.2 PDF prompt attachments with ordering, byte limits, and cache bypass")
    func validatesAndBridgesOptInPDFAttachments() throws {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        return
      }

      let visionCaps = LanguageModelCapabilities([.vision, .toolCalling])
      let textOnlyCaps = LanguageModelCapabilities([.toolCalling, .reasoning])
      let enabledPDF = PDFAttachmentOptions()
      #expect(enabledPDF.maxTotalBytes == 10 * 1024 * 1024)

      #expect(
        BridgedGenerationRequest.supportsDataAttachmentType(.pdf, capabilities: visionCaps, pdfAttachments: enabledPDF)
          == true)
      #expect(
        BridgedGenerationRequest.supportsDataAttachmentType(.pdf, capabilities: visionCaps, pdfAttachments: nil)
          == false)
      #expect(PDFAttachmentOptions(maxTotalBytes: 0).maxTotalBytes == 1)
      #expect(PDFAttachmentOptions(maxTotalBytes: -5).maxTotalBytes == 1)
      #expect(
        BridgedGenerationRequest.supportsDataAttachmentType(
          .pdf,
          capabilities: visionCaps,
          pdfAttachments: PDFAttachmentOptions(maxTotalBytes: 0),
        ) == false)
      #expect(
        BridgedGenerationRequest.supportsDataAttachmentType(
          .pdf,
          capabilities: visionCaps,
          pdfAttachments: PDFAttachmentOptions(maxTotalBytes: 4),
        ) == false)
      #expect(
        BridgedGenerationRequest.supportsDataAttachmentType(
          .pdf,
          capabilities: visionCaps,
          pdfAttachments: PDFAttachmentOptions(maxTotalBytes: 5),
        ) == true)
      #expect(
        BridgedGenerationRequest.supportsDataAttachmentType(
          .pdf,
          capabilities: textOnlyCaps,
          pdfAttachments: enabledPDF,
        ) == false)

      let pdfA = Data("%PDF-1.7\nhello".utf8)
      let pdfB = Data("%PDF-1.4\nworld!".utf8)
      let pngData = try makePNGData(width: 32, height: 24)

      // 1. PDF-only prompt bypasses image cache, sets hasPDFAttachments only, and stays multimodal in fold().
      let pdfOnlyCache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
      let pdfOnlyReq = makeRequest(entries: [
        .prompt(
          Transcript.Prompt(segments: [
            .attachment(
              Transcript.AttachmentSegment(
                content: .data(Transcript.DataAttachment(contentType: .pdf, content: pdfA)),
                label: "  Contract  ",
              )
            )
          ])
        )
      ])
      let pdfOnlyBridged = try BridgedGenerationRequest(
        pdfOnlyReq,
        pdfAttachments: PDFAttachmentOptions(maxTotalBytes: pdfA.count),
        capabilities: visionCaps,
        imageCache: pdfOnlyCache,
      )
      #expect(pdfOnlyBridged.hasImageAttachments == false)
      #expect(pdfOnlyBridged.hasPDFAttachments == true)
      #expect(pdfOnlyCache.entryCount == 0)
      guard case .prompt(let pdfOnlyContent) = pdfOnlyBridged.turns.first else {
        Issue.record("Expected PDF-only prompt")
        return
      }
      #expect(pdfOnlyContent.hasImages == false)
      #expect(pdfOnlyContent.hasPDFs == true)
      let foldedPDFOnly = pdfOnlyContent.fold(
        plainText: { _ in "UNEXPECTED_PLAIN" },
        multimodal: { $0.joined(separator: "|") },
        textPart: { "T:\($0)" },
        imagePart: { _ in "IMG" },
        pdfPart: { "PDF:\($0.count)" },
      )
      #expect(foldedPDFOnly == "T:Contract|PDF:\(pdfA.count)")

      // 2. Mixed prompt + multi-turn exact aggregate byte limit preserves order and caches only the image.
      let mixedCache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
      let exactLimit = pdfA.count + pdfB.count
      let mixedReq = makeRequest(entries: [
        .prompt(
          Transcript.Prompt(segments: [
            .text(.init(content: "Compare files")),
            .attachment(
              Transcript.AttachmentSegment(
                content: .data(Transcript.DataAttachment(contentType: .pdf, content: pdfA)),
                label: " Doc A ",
              )
            ),
            .attachment(
              Transcript.AttachmentSegment(
                content: .data(Transcript.DataAttachment(contentType: .png, content: pngData)),
                label: "  \n ",
              )
            ),
          ])
        ),
        .response(Transcript.Response(segments: [.text(.init(content: "Noted"))])),
        .prompt(
          Transcript.Prompt(segments: [
            .attachment(
              Transcript.AttachmentSegment(
                content: .data(Transcript.DataAttachment(contentType: .pdf, content: pdfB))
              )
            )
          ])
        ),
      ])
      let mixedBridged = try BridgedGenerationRequest(
        mixedReq,
        pdfAttachments: PDFAttachmentOptions(maxTotalBytes: exactLimit),
        capabilities: visionCaps,
        imageCache: mixedCache,
      )
      #expect(mixedBridged.hasImageAttachments == true)
      #expect(mixedBridged.hasPDFAttachments == true)
      #expect(mixedCache.entryCount == 1)
      guard case .prompt(let firstMixed) = mixedBridged.turns[0] else {
        Issue.record("Expected mixed prompt at index 0")
        return
      }
      let mappedMixed = firstMixed.mapParts(
        text: { "T:\($0)" },
        image: { "I:\($0.pixelWidth)x\($0.pixelHeight)" },
        pdf: { "P:\($0.count)" },
      )
      #expect(mappedMixed == ["T:Compare files", "T:Doc A", "P:\(pdfA.count)", "I:32x24"])

      // 3. One byte over the aggregate limit across prompts is rejected carrying the offending prompt entry.
      do {
        _ = try BridgedGenerationRequest(
          mixedReq,
          pdfAttachments: PDFAttachmentOptions(maxTotalBytes: exactLimit - 1),
          capabilities: visionCaps,
          imageCache: EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8),
        )
        Issue.record("Expected unsupportedTranscriptContent when aggregate PDF bytes exceed limit")
      } catch LanguageModelError.unsupportedTranscriptContent(let details) {
        #expect(details.unsupportedContent.count == 1)
        if case .prompt = details.unsupportedContent.first {
          // expected
        } else {
          Issue.record("Expected prompt entry in unsupportedContent")
        }
      }

      // 4. Rejects missing .vision, clamped/sub-header limits, empty data, invalid headers, instructions, and paired toolOutput.
      let invalidCases: [(Transcript.Entry, PDFAttachmentOptions?, LanguageModelCapabilities)] = [
        (
          .prompt(
            .init(segments: [
              .attachment(.init(content: .data(.init(contentType: .pdf, content: pdfA))))
            ])),
          nil,
          visionCaps,
        ),
        (
          .prompt(
            .init(segments: [
              .attachment(.init(content: .data(.init(contentType: .pdf, content: pdfA))))
            ])),
          PDFAttachmentOptions(maxTotalBytes: 0),
          visionCaps,
        ),
        (
          .prompt(
            .init(segments: [
              .attachment(.init(content: .data(.init(contentType: .pdf, content: pdfA))))
            ])),
          PDFAttachmentOptions(maxTotalBytes: 4),
          visionCaps,
        ),
        (
          .prompt(
            .init(segments: [
              .attachment(.init(content: .data(.init(contentType: .pdf, content: pdfA))))
            ])),
          enabledPDF,
          textOnlyCaps,
        ),
        (
          .prompt(
            .init(segments: [
              .attachment(.init(content: .data(.init(contentType: .pdf, content: Data()))))
            ])),
          enabledPDF,
          visionCaps,
        ),
        (
          .prompt(
            .init(segments: [
              .attachment(.init(content: .data(.init(contentType: .pdf, content: Data("%PDF".utf8)))))
            ])),
          enabledPDF,
          visionCaps,
        ),
        (
          .prompt(
            .init(segments: [
              .attachment(.init(content: .data(.init(contentType: .pdf, content: Data(" %PDF-1.4".utf8)))))
            ])),
          enabledPDF,
          visionCaps,
        ),
        (
          .instructions(
            .init(
              segments: [.attachment(.init(content: .data(.init(contentType: .pdf, content: pdfA))))],
              toolDefinitions: [],
            )),
          enabledPDF,
          visionCaps,
        ),
      ]
      for (entry, pdfOpts, caps) in invalidCases {
        do {
          _ = try BridgedGenerationRequest(
            makeRequest(entries: [entry]),
            pdfAttachments: pdfOpts,
            capabilities: caps,
            imageCache: EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8),
          )
          Issue.record("Expected unsupportedTranscriptContent for invalid PDF case")
        } catch LanguageModelError.unsupportedTranscriptContent(let details) {
          #expect(details.unsupportedContent.count == 1)
        }
      }

      // Paired toolOutput with PDF is rejected carrying the toolOutput entry, even when PDFs are enabled.
      let callArgs = try GeneratedContent(json: #"{"query":"doc"}"#)
      let pairedToolPDFReq = makeRequest(entries: [
        .prompt(.init(segments: [.text(.init(content: "Fetch doc"))])),
        .toolCalls(.init([.init(id: "call_pdf", toolName: "fetch", arguments: callArgs)])),
        .toolOutput(
          .init(
            id: "call_pdf",
            toolName: "fetch",
            segments: [.attachment(.init(content: .data(.init(contentType: .pdf, content: pdfA))))],
          )),
      ])
      do {
        _ = try BridgedGenerationRequest(
          pairedToolPDFReq,
          pdfAttachments: enabledPDF,
          capabilities: visionCaps,
          imageCache: EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8),
        )
        Issue.record("Expected unsupportedTranscriptContent for PDF inside paired toolOutput")
      } catch LanguageModelError.unsupportedTranscriptContent(let details) {
        #expect(details.unsupportedContent.count == 1)
        if case .toolOutput = details.unsupportedContent.first {
          // expected
        } else {
          Issue.record("Expected toolOutput entry in unsupportedContent")
        }
      }

      // Existing image attachment paths still do NOT reject missing .vision at runtime.
      let imageWithoutVision = try BridgedGenerationRequest(
        makeRequest(entries: [
          .prompt(
            .init(segments: [
              .attachment(.init(content: .data(.init(contentType: .png, content: pngData))))
            ]))
        ]),
        pdfAttachments: enabledPDF,
        capabilities: textOnlyCaps,
        imageCache: EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8),
      )
      #expect(imageWithoutVision.hasImageAttachments == true)
      #expect(imageWithoutVision.hasPDFAttachments == false)
    }
  #endif
}
