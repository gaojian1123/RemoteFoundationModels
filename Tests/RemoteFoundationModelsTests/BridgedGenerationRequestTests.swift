import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import RemoteFoundationModelsCore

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

  @Test("A result matches one earlier call, never a future call with the same ID")
  func chronologicalToolPairing() throws {
    let arguments = try GeneratedContent(json: #"{"query":"coffee"}"#)
    func call(_ id: String) -> Transcript.Entry {
      .toolCalls(.init([.init(id: id, toolName: "lookup", arguments: arguments)]))
    }
    func output(_ id: String, _ text: String) -> Transcript.Entry {
      .toolOutput(.init(id: id, toolName: "lookup", segments: [.text(.init(content: text))]))
    }
    let request = makeRequest(entries: [
      output("later", "early"), call("later"),
      call("reused"), output("reused", "first"), output("reused", "duplicate"),
      call("reused"), output("reused", "second"), call("reused"),
    ])
    let turns = try BridgedGenerationRequest(request).turns
    let calls = turns.flatMap { turn -> [String] in
      guard case .assistant(let assistant) = turn else { return [] }
      return assistant.toolCalls.map(\.id)
    }
    let results = turns.compactMap { turn -> String? in
      guard case .toolOutput(_, _, let content) = turn else { return nil }
      return content.plainText
    }
    #expect(calls == ["reused", "reused"])
    #expect(results == ["first", "second"])
  }

  @Test("One result keeps the most recent pending call with the same ID and name")
  func mostRecentPendingToolCall() throws {
    let earlier = try GeneratedContent(json: #"{"query":"coffee"}"#)
    let later = try GeneratedContent(json: #"{"query":"tea"}"#)
    let request = makeRequest(entries: [
      .toolCalls(.init([.init(id: "reused", toolName: "lookup", arguments: earlier)])),
      .toolCalls(.init([.init(id: "reused", toolName: "lookup", arguments: later)])),
      .toolOutput(.init(id: "reused", toolName: "lookup", segments: [.text(.init(content: "ok"))])),
    ])

    let turns = try BridgedGenerationRequest(request).turns
    try #require(turns.count == 2)
    guard case .assistant(let assistant) = turns[0], case .toolOutput("reused", "lookup", _) = turns[1] else {
      Issue.record("Expected a lookup followed by its result")
      return
    }
    #expect(assistant.toolCalls.map(\.arguments.jsonString) == [later.jsonString])
  }

  @Test(
    "An empty prompt clears pending calls without discarding completed pairs",
    arguments: [ReasoningReplayScope.currentTurn, .allTurns],
  )
  func emptyPromptResetsPendingToolCalls(_ scope: ReasoningReplayScope) throws {
    let arguments = try GeneratedContent(json: #"{"query":"tea"}"#)
    let image = try makeCGImage(width: 32, height: 32)
    let request = makeRequest(entries: [
      .toolCalls(
        .init([
          .init(id: "done", toolName: "lookup", arguments: arguments),
          .init(id: "late", toolName: "lookup", arguments: arguments),
        ])),
      .toolOutput(.init(id: "done", toolName: "lookup", segments: [.text(.init(content: "ok"))])),
      .prompt(.init(segments: [])),
      .toolOutput(
        .init(id: "late", toolName: "lookup", segments: [.attachment(.init(content: .image(.init(image))))])),
    ])

    let turns = try BridgedGenerationRequest(request, reasoningScope: scope).turns
    try #require(turns.count == 3)
    guard case .assistant(let assistant) = turns[0], case .toolOutput("done", "lookup", _) = turns[1],
      case .prompt(let prompt) = turns[2]
    else {
      Issue.record("Expected only the completed pair and the empty prompt")
      return
    }
    #expect(assistant.toolCalls.map(\.id) == ["done"])
    #expect(prompt.isEmpty)
  }

  @Test("Parallel calls and their results retain their independent transcript order")
  func preservesParallelToolOrder() throws {
    let arguments = try GeneratedContent(json: #"{"query":"tea"}"#)
    let request = makeRequest(entries: [
      .toolCalls(
        .init([
          .init(id: "a", toolName: "lookup", arguments: arguments),
          .init(id: "b", toolName: "lookup", arguments: arguments),
        ])),
      .toolOutput(.init(id: "b", toolName: "lookup", segments: [.text(.init(content: "B"))])),
      .toolOutput(.init(id: "a", toolName: "lookup", segments: [.text(.init(content: "A"))])),
    ])

    let turns = try BridgedGenerationRequest(request).turns
    try #require(turns.count == 3)
    guard case .assistant(let assistant) = turns[0],
      case .toolOutput(let firstID, _, let first) = turns[1],
      case .toolOutput(let secondID, _, let second) = turns[2]
    else {
      Issue.record("Expected parallel calls followed by two results")
      return
    }
    #expect(assistant.toolCalls.map(\.id) == ["a", "b"])
    #expect([firstID, secondID] == ["b", "a"])
    #expect([first.plainText, second.plainText] == ["B", "A"])
  }

  @Test("Filters orphaned calls and results with mismatched IDs or tool names before encoding attachments")
  func filtersOrphanedToolsBeforeEncodingAttachments() throws {
    let pairedArgs = try GeneratedContent(json: #"{"query":"coffee"}"#)
    let orphanArgs = try GeneratedContent(json: #"{"query":"orphan"}"#)
    let orphanImage = try makeCGImage(width: 64, height: 64)

    let extraOrphanSegments: [Transcript.Segment]
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        // Also verify unreadable image and invalid document bytes in orphaned outputs are never decoded or validated.
        extraOrphanSegments = [
          .attachment(
            Transcript.AttachmentSegment(
              content: .data(Transcript.DataAttachment(contentType: .png, content: Data("not-a-png".utf8)))
            )
          ),
          .attachment(
            Transcript.AttachmentSegment(
              content: .data(Transcript.DataAttachment(contentType: .pdf, content: Data("not-a-pdf".utf8)))
            )
          ),
        ]
      } else {
        extraOrphanSegments = []
      }
    #else
      extraOrphanSegments = []
    #endif
    let orphanOutputSegments: [Transcript.Segment] =
      [
        .text(.init(content: "stale")),
        .attachment(Transcript.AttachmentSegment(content: .image(Transcript.ImageAttachment(orphanImage)))),
      ] + extraOrphanSegments

    let request = makeRequest(entries: [
      .prompt(Transcript.Prompt(segments: [.text(.init(content: "Run lookup"))])),
      .toolCalls(
        Transcript.ToolCalls([
          Transcript.ToolCall(id: "call_paired", toolName: "lookup", arguments: pairedArgs),
          Transcript.ToolCall(id: "call_orphan", toolName: "lookup", arguments: orphanArgs),
        ])
      ),
      .toolOutput(.init(id: "call_paired", toolName: "other", segments: orphanOutputSegments)),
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

    let bridged = try BridgedGenerationRequest(request)
    #expect(bridged.turns.count == 3)

    // Skip orphaned tool output before decoding images or validating PDFs, even with multimodal tool outputs enabled.
    let bridgedWithPDFEnabled = try BridgedGenerationRequest(
      request,
      supportsToolMedia: true,
      support: .init(fileInputs: [.document(.pdf)]),
    )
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
    #expect(!outputContent.hasAttachments)

    // Only protocols with multimodal tool results can encode a paired image.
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
    do {
      _ = try BridgedGenerationRequest(pairedImageRequest, supportsToolMedia: false)
      Issue.record("Chat must reject a tool image before encoding")
    } catch LanguageModelError.unsupportedTranscriptContent(let details) {
      #expect(details.unsupportedContent.count == 1)
    }
    let bridgedWithToolImage = try BridgedGenerationRequest(pairedImageRequest, supportsToolMedia: true)
    guard case .toolOutput(let imgOutID, let imgToolName, let imgOutContent) = bridgedWithToolImage.turns[2] else {
      Issue.record("Expected paired multimodal toolOutput turn")
      return
    }
    #expect(imgOutID == "call_img")
    #expect(imgToolName == "screenshot")
    #expect(imgOutContent.hasAttachments)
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
      reasoningScope: .currentTurn,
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

    // With .allTurns, prior-turn reasoning is preserved too.
    let replayed = try BridgedGenerationRequest(
      makeRequest(entries: entries),
      reasoningScope: .allTurns,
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

    let bridged = try BridgedGenerationRequest(request, reasoningScope: .currentTurn)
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
    @Test("Retains OS 27.2 .data entries in order without breaking consecutive assistant turns")
    func retainsDataEntryWithoutBreakingAssistantTurn() throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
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
      #expect(assistant.items.count == 5)
      #expect(assistant.reasonings.count == 1)
      #expect(assistant.dataEntries.count == 1)
      #expect(assistant.joinedResponseText == "Part 1\nPart 2")
      if case .reasoning(_, _, let reasoningIdx) = assistant.items[0],
        case .data(let captured, let dataIdx) = assistant.items[1],
        case .response(_, _, let responseIdx) = assistant.items[2]
      {
        #expect(reasoningIdx == 1)
        #expect(dataIdx == 2)
        #expect(captured.content == Data("generated".utf8))
        #expect(responseIdx == 3)
      } else {
        Issue.record("Unexpected item order inside coalesced assistant turn")
      }
    }
  #endif

  // MARK: - Options Normalization

  @Test("Maps standard reasoning levels and preserves custom effort identifiers verbatim")
  func normalizesReasoningEffort() throws {
    let cases: [(ContextOptions.ReasoningLevel?, String?)] = [
      (.light, "low"),
      (.moderate, "medium"),
      (.deep, "high"),
      (.custom("  minimal \n\t "), "  minimal \n\t "),
      (nil, nil),
    ]

    for (level, expected) in cases {
      let req = makeRequest(entries: [], contextOptions: ContextOptions(reasoningLevel: level))
      let options = try BridgedGenerationRequest.Options(request: req)
      #expect(options.reasoningEffort == expected)
    }
  }

  @Test("Preserves explicit tool policy independently of local tools, sampling, token limits and schema")
  func normalizesToolsSamplingAndSchema() throws {
    let tool = makeToolDefinition()

    // A hosted tool may still satisfy the requirement.
    let noToolsReq = makeRequest(
      entries: [],
      tools: [],
      generationOptions: GenerationOptions(toolCallingMode: .required),
    )
    let noToolsOpts = try BridgedGenerationRequest.Options(request: noToolsReq)
    #expect(noToolsOpts.explicitToolCallingMode == .required)
    #expect(noToolsOpts.effectiveTools.isEmpty)

    let disallowedReq = makeRequest(
      entries: [],
      tools: [tool],
      generationOptions: GenerationOptions(toolCallingMode: .disallowed),
    )
    let disallowedOpts = try BridgedGenerationRequest.Options(request: disallowedReq)
    #expect(disallowedOpts.effectiveTools.isEmpty)
    #expect(disallowedOpts.explicitToolCallingMode == .disallowed)

    let defaultModeReq = makeRequest(entries: [], tools: [tool])
    let defaultModeOpts = try BridgedGenerationRequest.Options(request: defaultModeReq)
    #expect(defaultModeOpts.explicitToolCallingMode == nil)
    #expect(defaultModeOpts.effectiveTools.map(\.name) == ["lookup"])

    let allowed = try BridgedGenerationRequest.Options(
      request: makeRequest(entries: [], tools: [tool], generationOptions: .init(toolCallingMode: .allowed))
    )
    #expect(allowed.explicitToolCallingMode == .allowed)
    #expect(allowed.effectiveTools.map(\.name) == ["lookup"])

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
    #expect(bridgedRequired.options.explicitToolCallingMode == .required)
    #expect(bridgedRequired.options.effectiveTools.map(\.name) == ["lookup"])
    #expect(bridgedRequired.options.maximumResponseTokens == 512)
    #expect(
      bridgedRequired.options.sampling
        == BridgedGenerationRequest.Options.Sampling(temperature: 0.0, topP: nil, seed: nil)
    )

    // Explicit temperature wins over .greedy folding.
    let explicitTempOpts = try BridgedGenerationRequest.Options(
      request: makeRequest(
        entries: [],
        generationOptions: GenerationOptions(samplingMode: .greedy, temperature: 0.65),
      )
    )
    #expect(explicitTempOpts.sampling.temperature == 0.65)

    // Probability threshold + seed.
    let topPOpts = try BridgedGenerationRequest.Options(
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
        == BridgedGenerationRequest.Options.Sampling(temperature: 0.7, topP: 0.9, seed: 42)
    )
  }

  // MARK: - Image Encoding, Label Normalization, and mapParts/fold

  @Test("Encodes image attachments, trims labels, and supports mapParts/fold")
  func encodesImagesTrimsLabelsAndMapsParts() throws {
    let cg1 = try makeCGImage(width: 200, height: 100, red: 0.2)
    let cg2 = try makeCGImage(width: 100, height: 100, red: 0.8)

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
    let bridged = try BridgedGenerationRequest(request, imageEncoding: encoding)

    guard case .prompt(let multiContent) = bridged.turns[0] else {
      Issue.record("Expected multimodal prompt at index 0")
      return
    }
    #expect(multiContent.hasAttachments)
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
      document: { "P:\($0.data.count)" },
      audio: { "A:\($0.data.count)" },
    )
    #expect(mapped == ["T:Describe these", "T:Receipt photo", "I:120x60", "I:100x100"])

    // fold selects multimodal branch when images are present.
    let foldedMulti = multiContent.fold(
      plainText: { "PLAIN:\($0)" },
      multimodal: { "MULTI:\($0.joined(separator: ","))" },
      textPart: { "t(\($0))" },
      imagePart: { "img(\($0.pixelWidth))" },
      documentPart: { "pdf(\($0.data.count))" },
      audioPart: { "aud(\($0.data.count))" },
    )
    #expect(foldedMulti == "MULTI:t(Describe these),t(Receipt photo),img(120),img(100)")

    // Text-only prompt selects plainText branch in fold.
    guard case .prompt(let textContent) = bridged.turns[1] else {
      Issue.record("Expected text-only prompt at index 1")
      return
    }
    #expect(!textContent.hasAttachments)
    #expect(textContent.plainText == "Line 1\nLine 2")
    let foldedText = textContent.fold(
      plainText: { "PLAIN:\($0)" },
      multimodal: { _ in "UNEXPECTED" },
      textPart: { $0 },
      imagePart: { $0.mimeType },
      documentPart: { "pdf:\($0.data.count)" },
      audioPart: { "aud:\($0.data.count)" },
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
        document: { "\($0.data.count)" },
        audio: { "\($0.data.count)" },
      ).isEmpty)
    #expect(
      emptyContent.mapParts(
        emptyTextFallback: true,
        text: { $0 },
        image: { $0.mimeType },
        document: { "\($0.data.count)" },
        audio: { "\($0.data.count)" },
      ) == [""])
  }

  @Test("A new turn reads a replaced image even when its path, size, and modification date match")
  func readsReplacedFileURLAcrossTurns() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: url) }
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let samples = try [CGFloat(0.2), 0.8].map { red in
      try ImageEncoding.losslessPNG.encode(cgImage: makeCGImage(width: 1, height: 1, red: red)).data
    }
    try #require(samples[0].count == samples[1].count)
    var images: [EncodedImage] = []
    for data in samples {
      try data.write(to: url)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
      let image = Transcript.ImageAttachment(imageURL: url, orientation: .up)
      let request = makeRequest(entries: [.prompt(.init(segments: [.attachment(.init(content: .image(image)))]))])
      let bridged = try BridgedGenerationRequest(request)
      guard case .prompt(let content) = bridged.turns.first, case .image(let encoded, _) = content.parts.first else {
        Issue.record("Expected an encoded image")
        return
      }
      images.append(encoded)
    }
    #expect(images[0].data != images[1].data)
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
    let rotatedBridged = try BridgedGenerationRequest(rotatedRequest, imageEncoding: encoding)

    guard case .prompt(let rotatedContent) = rotatedBridged.turns.first,
      case .image(let rotatedImage, let label) = rotatedContent.parts.first
    else {
      Issue.record("Expected rotated image part")
      return
    }
    #expect(label == "Rotated receipt")
    #expect(rotatedImage.pixelWidth == 20)
    #expect(rotatedImage.pixelHeight == 40)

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
    let upBridged = try BridgedGenerationRequest(upRequest, imageEncoding: encoding)
    guard case .prompt(let upContent) = upBridged.turns.first,
      case .image(let upImage, _) = upContent.parts.first
    else {
      Issue.record("Expected explicit .up image part")
      return
    }
    #expect(upImage.pixelWidth == 40)
    #expect(upImage.pixelHeight == 20)
  }

  @Test("Native and data images require vision and a supported role before decoding")
  func rejectsDisallowedImagesBeforeEncoding() throws {
    let image = try makeCGImage(width: 8, height: 8)
    let extraSegments: [Transcript.Segment]
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        // Corrupt bytes ensure decoding would throw ImageEncodingError instead of unsupportedTranscriptContent.
        extraSegments = [.attachment(.init(content: .data(.init(contentType: .png, content: Data("not-a-png".utf8)))))]
      } else {
        extraSegments = []
      }
    #else
      extraSegments = []
    #endif
    let segments: [Transcript.Segment] = [.attachment(.init(content: .image(.init(image))))] + extraSegments
    let noVision = ModelSupport(capabilities: [], fileInputs: [.document(.pdf)])
    let toolArgs = try GeneratedContent(json: #"{"query":"x"}"#)
    for segment in segments {
      let denied: [([Transcript.Entry], ModelSupport)] = [
        ([.prompt(.init(segments: [segment]))], noVision),
        ([.response(.init(segments: [segment]))], .default),
        ([.reasoning(.init(segments: [segment]))], .default),
        (
          [
            .toolCalls(.init([.init(id: "c1", toolName: "lookup", arguments: toolArgs)])),
            .toolOutput(.init(id: "c1", toolName: "lookup", segments: [segment])),
          ],
          .default,
        ),
      ]
      for (entries, support) in denied {
        do {
          _ = try BridgedGenerationRequest(makeRequest(entries: entries), supportsToolMedia: false, support: support)
          Issue.record("Expected the image attachment to be rejected")
        } catch LanguageModelError.unsupportedTranscriptContent(let details) {
          #expect(details.unsupportedContent.count == 1)
        }
      }
    }
  }

  // MARK: - Audio header compatibility

  private static let audioHeaders: [(Data, Set<ModelSupport.AudioInputFormat>, Set<ModelSupport.AudioOutputFormat>)] = [
    (Data("RIFF0000WAVE".utf8), [.wav], [.wav]),
    (Data("OggS".utf8), [.ogg, .opus], [.opus]),
    (Data("fLaC".utf8), [.flac], [.flac]),
    (Data([0, 0, 0, 16]) + Data("ftypM4A ".utf8), [.m4a, .aac], [.m4a, .aac]),
    (Data("ADIF".utf8), [.aac], [.aac]),
    (Data("FORM0000AIFF".utf8), [.aiff], []),
    (Data("FORM0000AIFC".utf8), [.aiff], []),
    (Data([0x1A, 0x45, 0xDF, 0xA3]), [.webm], []),
    (Data("ID3".utf8), [.mp3], [.mp3, .aac, .m4a]),
    (Data([0xFF, 0xE3]), [.mp3], [.mp3, .aac, .m4a]),
    (Data([0xFF, 0xF1]), [.mp3, .aac], [.mp3, .aac, .m4a]),
    (Data([1, 0, 2, 0]), [], [.mp3, .aac, .m4a]),
  ]

  @Test("Audio attachments require evidence; output rejects definite container conflicts", arguments: audioHeaders)
  func audioHeaderCompatibility(
    _ bytes: Data, inputs: Set<ModelSupport.AudioInputFormat>, outputs: Set<ModelSupport.AudioOutputFormat>,
  ) {
    let inputMatches = ModelSupport.AudioInputFormat.allCases.filter { $0 != .linearPCM && $0.hasValidHeader(bytes) }
    let outputMatches = ModelSupport.AudioOutputFormat.allCases.filter {
      $0 != .linearPCM && $0.hasCompatibleHeader(bytes)
    }
    #expect(Set(inputMatches) == inputs)
    #expect(Set(outputMatches) == outputs)
  }

  // MARK: - OS 27.2 DataAttachment & supportsDataAttachmentType

  #if canImport(FoundationModels, _version: 2.1.14)
    @Test(
      "Encodes OS 27.2 image DataAttachment, rejects non-image DataAttachment, and checks supportsDataAttachmentType")
    func handles27_2DataAttachmentsAndSupportsType() throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        return
      }

      let vision = ModelSupport(capabilities: [.vision, .toolCalling])
      let textOnly = ModelSupport(capabilities: [.toolCalling, .reasoning])
      #expect(BridgedGenerationRequest.supportsDataAttachmentType(.image, support: vision))
      #expect(BridgedGenerationRequest.supportsDataAttachmentType(.png, support: vision))
      #expect(BridgedGenerationRequest.supportsDataAttachmentType(.jpeg, support: vision))
      #expect(!BridgedGenerationRequest.supportsDataAttachmentType(.plainText, support: vision))
      #expect(!BridgedGenerationRequest.supportsDataAttachmentType(.png, support: textOnly))

      let pngData = try makePNGData(width: 64, height: 48)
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
      let bridged = try BridgedGenerationRequest(imageRequest)
      guard case .prompt(let content) = bridged.turns.first,
        case .image(let encoded, let label) = content.parts.first
      else {
        Issue.record("Expected encoded DataAttachment image")
        return
      }
      #expect(label == "PNG receipt")
      #expect(encoded.mimeType == "image/jpeg")
      #expect(encoded.pixelWidth == 64)
      #expect(encoded.pixelHeight == 48)

      let unknownImage = try #require(UTType(filenameExtension: "rfm-unknown-image", conformingTo: .image))
      for (type, bytes) in [(UTType.pdf, Data("%PDF-1.4".utf8)), (unknownImage, Data("not-an-image".utf8))] {
        #expect(!BridgedGenerationRequest.supportsDataAttachmentType(type, support: vision))
        let file = Transcript.DataAttachment(contentType: type, content: bytes)
        let request = makeRequest(entries: [.prompt(.init(segments: [.attachment(.init(content: .data(file)))]))])
        do {
          _ = try BridgedGenerationRequest(request, support: vision)
          Issue.record("Expected the declared type \(type) to be rejected before decoding")
        } catch LanguageModelError.unsupportedTranscriptContent(let details) {
          #expect(details.unsupportedContent.count == 1)
        }
      }
    }

    @Test("Declared PDFs preserve order and bytes across prompts without requiring vision")
    func validatesAndBridgesOptInPDFAttachments() throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        return
      }

      let vision = ModelSupport(fileInputs: [.document(.pdf)])
      let noVision = ModelSupport(capabilities: [], fileInputs: [.document(.pdf)])
      #expect(BridgedGenerationRequest.supportsDataAttachmentType(.pdf, support: noVision))
      #expect(!BridgedGenerationRequest.supportsDataAttachmentType(.pdf, support: .default))

      let pdfA = Data("%PDF-1.7\nhello".utf8)
      let pdfB = Data("%PDF-1.4\n".utf8) + Data(repeating: 0x20, count: 10 * 1024 * 1024)
      let pngData = try makePNGData(width: 32, height: 24)

      // 1. PDF-only prompt doesn't require vision and stays multimodal in fold().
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
        support: noVision,
      )
      guard case .prompt(let pdfOnlyContent) = pdfOnlyBridged.turns.first else {
        Issue.record("Expected PDF-only prompt")
        return
      }
      #expect(pdfOnlyContent.parts == [.document(.init(format: .pdf, data: pdfA), label: "Contract")])
      let foldedPDFOnly = pdfOnlyContent.fold(
        plainText: { _ in "UNEXPECTED_PLAIN" },
        multimodal: { $0.joined(separator: "|") },
        textPart: { "T:\($0)" },
        imagePart: { _ in "IMG" },
        documentPart: { "PDF:\($0.data.count)" },
        audioPart: { "AUD:\($0.data.count)" },
      )
      #expect(foldedPDFOnly == "T:Contract|PDF:\(pdfA.count)")

      // 2. A large document in a later prompt doesn't change which inputs the model accepts.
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
        support: vision,
      )
      guard case .prompt(let firstMixed) = mixedBridged.turns[0] else {
        Issue.record("Expected mixed prompt at index 0")
        return
      }
      let mappedMixed = firstMixed.mapParts(
        text: { "T:\($0)" },
        image: { "I:\($0.pixelWidth)x\($0.pixelHeight)" },
        document: { "P:\($0.data.count)" },
        audio: { "A:\($0.data.count)" },
      )
      #expect(mappedMixed == ["T:Compare files", "T:Doc A", "P:\(pdfA.count)", "I:32x24"])

      guard case .prompt(let last) = mixedBridged.turns.last, case .document(let document, _) = last.parts.first else {
        Issue.record("Expected the retained document")
        return
      }
      #expect(document.data == pdfB)

      // 3. PDF validation applies independently of image support.
      func pdfPrompt(_ data: Data) -> Transcript.Entry {
        .prompt(.init(segments: [.attachment(.init(content: .data(.init(contentType: .pdf, content: data))))]))
      }
      let invalidCases: [Transcript.Entry] = [
        pdfPrompt(Data()), pdfPrompt(Data("%PDF".utf8)), pdfPrompt(Data(" %PDF-1.4".utf8)),
        .instructions(
          .init(
            segments: [.attachment(.init(content: .data(.init(contentType: .pdf, content: pdfA))))],
            toolDefinitions: [],
          )),
      ]
      for entry in invalidCases {
        do {
          _ = try BridgedGenerationRequest(makeRequest(entries: [entry]), support: noVision)
          Issue.record("Expected unsupportedTranscriptContent for invalid PDF case")
        } catch LanguageModelError.unsupportedTranscriptContent(let details) {
          #expect(details.unsupportedContent.count == 1)
        }
      }
    }
  #endif
}
