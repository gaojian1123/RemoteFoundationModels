import CoreGraphics
import Foundation
import FoundationModels
import Synchronization
import Testing
import UniformTypeIdentifiers
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Generable
private struct ChatReceiptSummary {
  @Guide(description: "Merchant name")
  var merchant: String

  @Guide(description: "Score 1..10", .range(1...10))
  var score: Int

  @Guide(description: "Optional note")
  var note: String?
}

private final class ParallelPriceTool: Tool, Sendable {
  let name = "lookup_price"
  let description = "Look up item price."
  let calls = Mutex<[String]>([])

  @Generable
  struct Arguments {
    @Guide(description: "Item name")
    var item: String
  }

  func call(arguments: Arguments) async throws -> String {
    calls.withLock { $0.append(arguments.item) }
    return "{\"item\":\"\(arguments.item)\",\"cents\":450}"
  }
}

private func makeSampleCGImage(width: Int = 32, height: Int = 16) throws -> CGImage {
  let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
  let ctx = try #require(
    CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: cs,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
    ))
  ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1.0)
  ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
  return try #require(ctx.makeImage())
}

@Suite("OpenAIChatCompletionsModel Tools, Structured Output & Images")
struct OpenAIChatCompletionsToolsAndStructuredTests {
  @Test("Assembles parallel tool calls with colliding index: 0 via Place(index, order) and omits tools on .disallowed")
  func handlesCollidingToolIndicesAndDisallowedMode() async throws {
    let finalSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Both items cost 450 cents."},"finish_reason":"stop"}]}

      data: {"choices":[],"usage":{"prompt_tokens":45,"completion_tokens":8,"total_tokens":53}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-colliding-tools.sse", chunking: .splitUTF8AndCRLF),
      .stream(chunks: [Data(finalSSE.utf8)]),
      .stream(chunks: [Data(finalSSE.utf8)]),
    ])
    let tool = ParallelPriceTool()
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [tool])
    let response = try await session.respond(to: "Price coffee and tea")
    #expect(response.content == "Both items cost 450 cents.")
    #expect(tool.calls.withLock { Set($0) } == ["coffee", "tea"])

    // Request 2 should replay both paired tool calls and both tool outputs
    let req2Body = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    let req2Msgs = try #require(req2Body["messages"]?.arrayValue)
    let toolOutputs = req2Msgs.filter { $0["role"] == .string("tool") }
    #expect(toolOutputs.count == 2)

    // Verify `.disallowed` omits `tools` and `tool_choice` completely
    let disallowedOptions = GenerationOptions(toolCallingMode: .disallowed)
    _ = try await session.respond(to: "No tools now", options: disallowedOptions)
    let req3Body = try JSONObject.parse(try #require(transport.recordedRequests[2].body))
    #expect(req3Body["tools"] == nil)
    #expect(req3Body["tool_choice"] == nil)
  }

  @Test("ToolPairing prunes orphaned tool calls and orphaned tool outputs before sending")
  func prunesOrphanedToolCallsAndOutputs() async throws {
    let pairedArgs = try GeneratedContent(json: #"{"item":"coffee"}"#)
    let orphanArgs = try GeneratedContent(json: #"{"item":"orphan"}"#)

    let transcript = Transcript(entries: [
      .prompt(.init(segments: [.text(.init(content: "Check prices"))])),
      .toolCalls(
        .init([
          .init(id: "call_ok", toolName: "lookup_price", arguments: pairedArgs),
          .init(id: "call_orphan", toolName: "lookup_price", arguments: orphanArgs),
        ])),
      .toolOutput(.init(id: "call_ok", toolName: "lookup_price", segments: [.text(.init(content: "450"))])),
      .toolOutput(.init(id: "output_orphan", toolName: "lookup_price", segments: [.text(.init(content: "999"))])),
    ])

    let replySSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Clean."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(replySSE.utf8)])])
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, transcript: transcript)
    let reply = try await session.respond(to: "Continue")
    #expect(reply.content == "Clean.")

    let body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let messages = try #require(body["messages"]?.arrayValue)
    let assistant = try #require(messages.first(where: { $0["role"] == .string("assistant") })?.objectValue)
    let calls = try #require(assistant["tool_calls"]?.arrayValue)
    #expect(calls.count == 1)
    #expect(calls[0]["id"] == .string("call_ok"))

    let outputs = messages.filter { $0["role"] == .string("tool") }
    #expect(outputs.count == 1)
    #expect(outputs[0]["tool_call_id"] == .string("call_ok"))
  }

  @Test(
    "Streams structured output Tier 1 -> automatic Tier 2 portableSchema retry and enforces client-side GuideViolations"
  )
  func streamsStructuredOutputTier1Tier2AndGuideCheck() async throws {
    let compatEvents = Mutex<[CompatibilityEvent]>([])
    let transport = StubHTTPTransport([
      .json(
        statusCode: 400,
        body: #"{"error":{"message":"Unsupported json_schema keyword: minimum is not supported"}}"#,
      ),
      try .sseFixture(named: "openai-chat-structured-stream.sse", chunking: .splitUTF8AndCRLF),
    ])

    // Note: Tier 1 -> Tier 2 works under default `.strict` policy!
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(compatibilityPolicy: .strict),
      transport: transport,
      compatibilityEventObserver: { event in
        compatEvents.withLock { $0.append(event) }
      },
    )

    let session = LanguageModelSession(model: model)
    var partialMerchants: [String] = []
    var finalSummary: ChatReceiptSummary?
    let stream = session.streamResponse(to: "Parse receipt", generating: ChatReceiptSummary.self)
    for try await partial in stream {
      if let m = partial.content.merchant {
        partialMerchants.append(m)
      }
    }
    finalSummary = try await stream.collect().content

    #expect(finalSummary?.merchant == "Blue Bottle")
    #expect(finalSummary?.score == 9)
    #expect(finalSummary?.note == nil)
    #expect(!partialMerchants.isEmpty)

    // Verify Request 1 sent strict schema with `minimum`, Request 2 sent portableSchema without `minimum`
    #expect(transport.recordedRequests.count == 2)
    let req1 = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let req2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    #expect(req1["stream"] == .bool(true))
    #expect(req1["response_format"]?["json_schema"]?["schema"]?["properties"]?["score"]?["minimum"] != nil)
    #expect(req2["response_format"]?["json_schema"]?["schema"]?["properties"]?["score"]?["minimum"] == nil)

    let events = compatEvents.withLock { $0 }
    #expect(events.count == 1)
    if case .downgradedStructuredOutputToPortableSchema = events[0] {
      // expected
    } else {
      Issue.record("Expected downgradedStructuredOutputToPortableSchema, got \(events[0])")
    }

    // Now verify GuideViolations throws GeneratedContent.ParsingError without any implicit repair call!
    let invalidRangeSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"{\\"merchant\\":\\"Cafe\\",\\"score\\":42,\\"note\\":null}"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let violationTransport = StubHTTPTransport([.stream(chunks: [Data(invalidRangeSSE.utf8)])])
    let violationModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      transport: violationTransport,
    )
    let violationSession = LanguageModelSession(model: violationModel)
    do {
      _ = try await violationSession.respond(to: "Parse", generating: ChatReceiptSummary.self)
      Issue.record("Expected GeneratedContent.ParsingError on @Guide violation")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains("42"))
      #expect(violationTransport.recordedRequests.count == 1)
    }
  }

  @Test("Tier 3 json_object with Markdown fence stripping is opt-in only")
  func tier3JSONObjectIsOptInAndStripsFences() async throws {
    let fencedSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"```json\\n{\\"merchant\\":\\"Roastery\\",\\"score\\":7,\\"note\\":\\"ok\\"}\\n```"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let optInTransport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"response_format json_schema is not supported"}}"#),
      .stream(chunks: [Data(fencedSSE.utf8)]),
    ])
    let optInModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      modelID: "legacy-model",
      authentication: .apiKey("sk-test"),
      options: .init(allowsJSONObjectFallback: true),
      transport: optInTransport,
    )
    let session = LanguageModelSession(model: optInModel)
    let parsed = try await session.respond(to: "Extract", generating: ChatReceiptSummary.self)
    #expect(parsed.content.merchant == "Roastery")
    #expect(parsed.content.score == 7)
    #expect(optInTransport.recordedRequests.count == 2)

    let req2 = try JSONObject.parse(try #require(optInTransport.recordedRequests[1].body))
    #expect(req2["response_format"]?["type"] == .string("json_object"))

    // Default (`allowsJSONObjectFallback: false`) MUST NOT fall back to json_object!
    let defaultTransport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"response_format json_schema is not supported"}}"#)
    ])
    let defaultModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      modelID: "legacy-model",
      authentication: .apiKey("sk-test"),
      transport: defaultTransport,
    )
    let defaultSession = LanguageModelSession(model: defaultModel)
    do {
      _ = try await defaultSession.respond(to: "Extract", generating: ChatReceiptSummary.self)
      Issue.record("Expected failure when Tier 3 json_object fallback is disabled by default")
    } catch is RemoteModelError {
      #expect(defaultTransport.recordedRequests.count == 1)
    }
  }

  @Test("Tier 3 json_object allows omitting optional @Generable properties while still enforcing @Guide constraints")
  func tier3JSONObjectAllowsOmittedOptionalAndEnforcesGuides() async throws {
    // Optional `note` is legitimately omitted in Tier 3 json_object output.
    let omittedOptionalSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"{\\"merchant\\":\\"Roastery\\",\\"score\\":7}"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let passTransport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"response_format json_schema is not supported"}}"#),
      .stream(chunks: [Data(omittedOptionalSSE.utf8)]),
    ])
    let passModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      modelID: "legacy-model",
      authentication: .apiKey("sk-test"),
      options: .init(allowsJSONObjectFallback: true),
      transport: passTransport,
    )
    let passSession = LanguageModelSession(model: passModel)
    let parsed = try await passSession.respond(to: "Extract", generating: ChatReceiptSummary.self)
    #expect(parsed.content.merchant == "Roastery")
    #expect(parsed.content.score == 7)
    #expect(parsed.content.note == nil)

    // Omitting optional `note` while violating `@Guide(.range(1...10))` on `score` MUST still fail.
    let invalidGuideSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"{\\"merchant\\":\\"Roastery\\",\\"score\\":99}"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let failTransport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"response_format json_schema is not supported"}}"#),
      .stream(chunks: [Data(invalidGuideSSE.utf8)]),
    ])
    let failModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      modelID: "legacy-model",
      authentication: .apiKey("sk-test"),
      options: .init(allowsJSONObjectFallback: true),
      transport: failTransport,
    )
    let failSession = LanguageModelSession(model: failModel)
    do {
      _ = try await failSession.respond(to: "Extract", generating: ChatReceiptSummary.self)
      Issue.record("Expected GeneratedContent.ParsingError when @Guide range is violated")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains("99"))
    }
  }

  @Test("tokenUsageObserver reports exact usage even when client-side schema validation throws ParsingError")
  func tokenUsageObserverReportsUsageOnParsingError() async throws {
    let invalidSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"{\\"merchant\\":\\"Cafe\\",\\"score\\":99}"},"finish_reason":"stop"}]}

      data: {"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":34,"prompt_tokens_details":{"cached_tokens":40},"completion_tokens_details":{"reasoning_tokens":12}}}

      data: [DONE]

      """
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let transport = StubHTTPTransport([.stream(chunks: [Data(invalidSSE.utf8)])])
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      transport: transport,
      tokenUsageObserver: { usage in
        observedUsage.withLock { $0.append(usage) }
      },
    )
    let session = LanguageModelSession(model: model)
    do {
      _ = try await session.respond(to: "Parse", generating: ChatReceiptSummary.self)
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch is GeneratedContent.ParsingError {
      // expected
    }
    let recorded = observedUsage.withLock { $0 }
    #expect(
      recorded == [RemoteTokenUsage(inputTokens: 120, outputTokens: 34, cachedInputTokens: 40, reasoningTokens: 12)])
  }

  @Test("Encodes native image attachments with label into image_url data URIs and rejects attachments in instructions")
  func encodesNativeImageAttachmentsAndRejectsInstructionAttachments() async throws {
    let replySSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Looks like a blue rectangle."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(replySSE.utf8)])])
    let observed = Mutex<[OutboundRequestSnapshot]>([])

    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-img"),
      options: .init(imageEncoding: ImageEncoding(format: .jpeg(quality: 0.8), maxLongEdge: 16)),
      transport: transport,
      outboundRequestObserver: { snap in
        observed.withLock { $0.append(snap) }
      },
    )

    let cgImage = try makeSampleCGImage(width: 64, height: 32)
    let session = LanguageModelSession(model: model)
    let prompt = Prompt {
      "Describe this image."
      Attachment(cgImage).label("Receipt photo")
    }
    let reply = try await session.respond(to: prompt)
    #expect(reply.content == "Looks like a blue rectangle.")

    let snapshots = observed.withLock { $0 }
    #expect(snapshots.count == 1)
    #expect(snapshots[0].hasImageAttachments == true)

    let reqBody = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let userMsg = try #require(
      reqBody["messages"]?.arrayValue?.first(where: { $0["role"] == .string("user") })?.objectValue)
    let parts = try #require(userMsg["content"]?.arrayValue)
    #expect(parts.count == 3)
    #expect(parts[0] == .object(["type": .string("text"), "text": .string("Describe this image.")]))
    #expect(parts[1] == .object(["type": .string("text"), "text": .string("Receipt photo")]))
    let imageURL = try #require(parts[2]["image_url"]?["url"]?.stringValue)
    #expect(imageURL.hasPrefix("data:image/jpeg;base64,"))

    // Verify lossless PNG encoding serializes as data:image/png;base64,...
    let pngTransport = StubHTTPTransport([.stream(chunks: [Data(replySSE.utf8)])])
    let pngModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-img"),
      options: .init(imageEncoding: .losslessPNG),
      transport: pngTransport,
    )
    _ = try await LanguageModelSession(model: pngModel).respond(to: prompt)
    let pngReqBody = try JSONObject.parse(try #require(pngTransport.recordedRequests[0].body))
    let pngUserMsg = try #require(
      pngReqBody["messages"]?.arrayValue?.first(where: { $0["role"] == .string("user") })?.objectValue)
    let pngParts = try #require(pngUserMsg["content"]?.arrayValue)
    let pngImageURL = try #require(pngParts[2]["image_url"]?["url"]?.stringValue)
    #expect(pngImageURL.hasPrefix("data:image/png;base64,"))

    // Reject attachment inside instructions with zero network calls
    let rejectTransport = StubHTTPTransport([])
    let rejectModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-img"),
      transport: rejectTransport,
    )
    let badTranscript = Transcript(entries: [
      .instructions(
        .init(
          segments: [.attachment(.init(content: .image(.init(cgImage))))],
          toolDefinitions: [],
        )),
      .prompt(.init(segments: [.text(.init(content: "Hi"))])),
    ])
    let rejectSession = LanguageModelSession(model: rejectModel, transcript: badTranscript)
    do {
      _ = try await rejectSession.respond(to: "Go")
      Issue.record("Expected LanguageModelError.unsupportedTranscriptContent")
    } catch LanguageModelError.unsupportedTranscriptContent {
      #expect(rejectTransport.recordedRequests.isEmpty)
    }

    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        #expect(try await model.supportsDataAttachmentType(.jpeg) == true)
        #expect(try await model.supportsDataAttachmentType(.pdf) == false)
      }
    #endif
  }

  @Test("Decodes legacy OpenAIChatCompletionsOptions JSON missing pdfAttachments or with null as nil")
  func decodesLegacyOptionsWithoutPDFAttachments() throws {
    let encodedDefault = try JSONEncoder().encode(OpenAIChatCompletionsOptions.default)
    var jsonObject = try JSONObject.parse(encodedDefault)
    jsonObject.removeValue(forKey: "pdfAttachments")
    let missingDecoded = try JSONDecoder().decode(OpenAIChatCompletionsOptions.self, from: jsonObject.encodedData())
    #expect(missingDecoded.pdfAttachments == nil)

    jsonObject["pdfAttachments"] = .null
    let nullDecoded = try JSONDecoder().decode(OpenAIChatCompletionsOptions.self, from: jsonObject.encodedData())
    #expect(nullDecoded.pdfAttachments == nil)

    let withPDF = OpenAIChatCompletionsOptions(pdfAttachments: PDFAttachmentOptions(maxTotalBytes: 8192))
    let roundTripped = try JSONDecoder().decode(
      OpenAIChatCompletionsOptions.self,
      from: try JSONEncoder().encode(withPDF),
    )
    #expect(roundTripped.pdfAttachments == PDFAttachmentOptions(maxTotalBytes: 8192))
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    @Test(
      "Encodes opt-in OS 27.2 PDF prompts as Chat Completions file parts, keeps PDF-only multimodal, and rejects invalid cases"
    )
    func supportsOptInPDFAttachments() async throws {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        return
      }

      let baseURL = try #require(URL(string: "https://api.openai.com/v1"))
      let pdfBytes = Data("%PDF-1.7\nchat-doc-body\n%%EOF".utf8)
      let pdfBytesB = Data("%PDF-1.4\nsecond-chat-doc".utf8)
      let replySSE = """
        data: {"choices":[{"index":0,"delta":{"content":"Read the PDF."},"finish_reason":"stop"}]}

        data: [DONE]

        """
      let transport = StubHTTPTransport([
        .stream(chunks: [Data(replySSE.utf8)]),
        .stream(chunks: [Data(replySSE.utf8)]),
      ])
      let observed = Mutex<[OutboundRequestSnapshot]>([])
      let model = OpenAIChatCompletionsModel(
        baseURL: baseURL,
        modelID: "gpt-5.2",
        authentication: .apiKey("sk-chat"),
        options: .init(pdfAttachments: .init(maxTotalBytes: pdfBytes.count)),
        transport: transport,
        outboundRequestObserver: { snap in
          observed.withLock { $0.append(snap) }
        },
      )
      #expect(try await model.supportsDataAttachmentType(.pdf) == true)

      let noVisionModel = OpenAIChatCompletionsModel(
        baseURL: baseURL,
        modelID: "gpt-5.2",
        authentication: .apiKey("sk-chat"),
        options: .init(pdfAttachments: .default),
        capabilities: LanguageModelCapabilities([.toolCalling]),
      )
      #expect(try await noVisionModel.supportsDataAttachmentType(.pdf) == false)

      // 1. PDF-only prompt stays multimodal (array, not plain string) with exact Chat Completions wire shape.
      let pdfOnlyPrompt = Prompt {
        Attachment(TestDataAttachment(contentType: .pdf, data: pdfBytes))
      }
      _ = try await LanguageModelSession(model: model).respond(to: pdfOnlyPrompt)

      // 2. Mixed prompt preserves text, trimmed label, PDF, and image order.
      let cgImage = try makeSampleCGImage(width: 32, height: 16)
      let mixedPrompt = Prompt {
        "Inspect both attachments."
        Attachment(TestDataAttachment(contentType: .pdf, data: pdfBytes)).label("  Policy PDF  ")
        Attachment(cgImage).label("Chart")
      }
      _ = try await LanguageModelSession(model: model).respond(to: mixedPrompt)

      let snapshots = observed.withLock { $0 }
      #expect(snapshots.count == 2)
      #expect(snapshots[0].hasImageAttachments == false)
      #expect(snapshots[0].hasPDFAttachments == true)
      #expect(snapshots[1].hasImageAttachments == true)
      #expect(snapshots[1].hasPDFAttachments == true)

      let pdfOnlyBody = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
      let pdfOnlyUser = try #require(
        pdfOnlyBody["messages"]?.arrayValue?.first(where: { $0["role"] == .string("user") })?.objectValue)
      let pdfOnlyParts = try #require(pdfOnlyUser["content"]?.arrayValue)
      #expect(pdfOnlyParts.count == 1)
      #expect(pdfOnlyParts[0]["type"] == .string("file"))
      #expect(pdfOnlyParts[0]["file"]?["filename"] == .string("document.pdf"))
      let fileData = try #require(pdfOnlyParts[0]["file"]?["file_data"]?.stringValue)
      #expect(fileData.hasPrefix("data:application/pdf;base64,"))
      let roundTripped = try #require(
        Data(base64Encoded: String(fileData.dropFirst("data:application/pdf;base64,".count))))
      #expect(roundTripped == pdfBytes)

      let mixedBody = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
      let mixedUser = try #require(
        mixedBody["messages"]?.arrayValue?.first(where: { $0["role"] == .string("user") })?.objectValue)
      let mixedParts = try #require(mixedUser["content"]?.arrayValue)
      #expect(mixedParts.count == 5)
      #expect(mixedParts[0] == .object(["type": .string("text"), "text": .string("Inspect both attachments.")]))
      #expect(mixedParts[1] == .object(["type": .string("text"), "text": .string("Policy PDF")]))
      #expect(mixedParts[2]["type"] == .string("file"))
      #expect(mixedParts[3] == .object(["type": .string("text"), "text": .string("Chart")]))
      #expect(mixedParts[4]["type"] == .string("image_url"))

      // 3. Rejections dispatch zero HTTP requests (disabled, missing .vision, invalid header, multi-PDF over-limit, paired toolOutput).
      let rejectTransport = StubHTTPTransport()
      let rejectCases: [(OpenAIChatCompletionsModel, Transcript?, Prompt)] = [
        (
          OpenAIChatCompletionsModel(
            baseURL: baseURL,
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-chat"),
            transport: rejectTransport,
          ),
          nil,
          pdfOnlyPrompt,
        ),
        (
          OpenAIChatCompletionsModel(
            baseURL: baseURL,
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-chat"),
            options: .init(pdfAttachments: .default),
            capabilities: LanguageModelCapabilities([.toolCalling]),
            transport: rejectTransport,
          ),
          nil,
          pdfOnlyPrompt,
        ),
        (
          OpenAIChatCompletionsModel(
            baseURL: baseURL,
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-chat"),
            options: .init(pdfAttachments: .default),
            transport: rejectTransport,
          ),
          nil,
          Prompt { Attachment(TestDataAttachment(contentType: .pdf, data: Data("not-pdf".utf8))) },
        ),
        (
          OpenAIChatCompletionsModel(
            baseURL: baseURL,
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-chat"),
            options: .init(pdfAttachments: .init(maxTotalBytes: pdfBytes.count + pdfBytesB.count - 1)),
            transport: rejectTransport,
          ),
          nil,
          Prompt {
            Attachment(TestDataAttachment(contentType: .pdf, data: pdfBytes))
            Attachment(TestDataAttachment(contentType: .pdf, data: pdfBytesB))
          },
        ),
        (
          OpenAIChatCompletionsModel(
            baseURL: baseURL,
            modelID: "gpt-5.2",
            authentication: .apiKey("sk-chat"),
            options: .init(pdfAttachments: .default),
            transport: rejectTransport,
          ),
          Transcript(entries: [
            .prompt(.init(segments: [.text(.init(content: "Lookup"))])),
            .toolCalls(
              .init([
                .init(id: "chat_pdf_1", toolName: "fetch", arguments: try GeneratedContent(json: #"{"q":"1"}"#))
              ])),
            .toolOutput(
              .init(
                id: "chat_pdf_1",
                toolName: "fetch",
                segments: [.attachment(.init(content: .data(.init(contentType: .pdf, content: pdfBytes))))],
              )),
          ]),
          Prompt("Continue"),
        ),
      ]
      for (modelCase, transcriptCase, promptCase) in rejectCases {
        let session =
          if let transcriptCase {
            LanguageModelSession(model: modelCase, transcript: transcriptCase)
          } else {
            LanguageModelSession(model: modelCase)
          }
        do {
          _ = try await session.respond(to: promptCase)
          Issue.record("Expected unsupportedTranscriptContent")
        } catch LanguageModelError.unsupportedTranscriptContent(let details) {
          #expect(details.unsupportedContent.count == 1)
        }
      }
      #expect(rejectTransport.recordedRequests.isEmpty)
    }
  #endif
}
