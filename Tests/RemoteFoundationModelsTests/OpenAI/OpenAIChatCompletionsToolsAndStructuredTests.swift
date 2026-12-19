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
      id: "gpt-5.2",
      endpoint: .init(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey("sk-test"), transport: transport),
    )
    let session = LanguageModelSession(model: model, tools: [tool])
    let response = try await session.respond(to: "Price coffee and tea")
    #expect(response.content == "Both items cost 450 cents.")
    #expect(tool.calls.withLock { Set($0) } == ["coffee", "tea"])

    // Request 2 should replay both paired tool calls and both tool outputs
    let req2Body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let req2Msgs = try #require(req2Body["messages"]?.arrayValue)
    let toolOutputs = req2Msgs.filter { $0["role"] == .string("tool") }
    #expect(toolOutputs.count == 2)

    // Verify `.disallowed` omits `tools` and `tool_choice` completely
    let disallowedOptions = GenerationOptions(toolCallingMode: .disallowed)
    _ = try await session.respond(to: "No tools now", options: disallowedOptions)
    let req3Body = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    #expect(req3Body["tools"] == nil)
    #expect(req3Body["tool_choice"] == nil)
  }

  @Test("Interleaved call IDs sharing an index continue their own argument fragments")
  func interleavedToolIdentifiers() async throws {
    let sse = #"""
      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"A","function":{"name":"lookup_price","arguments":"{\"item\":\"cof"}}]}}]}

      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"B","function":{"name":"lookup_price","arguments":"{\"item\":\"t"}}]}}]}

      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"A","function":{"arguments":"f"}}]}}]}

      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"ee\"}"}}]}}]}

      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"B","function":{"arguments":"ea\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """#
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "openai-chat-basic-stream.sse"),
    ])
    let tool = ParallelPriceTool()
    let model = OpenAIChatCompletionsModel(
      id: "test", endpoint: .init(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: transport),
    )
    _ = try await LanguageModelSession(model: model, tools: [tool]).respond(to: "Coffee and tea")
    #expect(tool.calls.withLock { $0.sorted() } == ["coffee", "tea"])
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
      id: "gpt-5.2",
      endpoint: .init(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey("sk-test"), transport: transport),
    )
    let session = LanguageModelSession(model: model, transcript: transcript)
    let reply = try await session.respond(to: "Continue")
    #expect(reply.content == "Clean.")

    let body = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let messages = try #require(body["messages"]?.arrayValue)
    let assistant = try #require(messages.first(where: { $0["role"] == .string("assistant") })?.objectValue)
    let calls = try #require(assistant["tool_calls"]?.arrayValue)
    #expect(calls.count == 1)
    #expect(calls[0]["id"] == .string("call_ok"))

    let outputs = messages.filter { $0["role"] == .string("tool") }
    #expect(outputs.count == 1)
    #expect(outputs[0]["tool_call_id"] == .string("call_ok"))
  }

  @Test("Streams structured output with strict & portable schemaEncoding and enforces client-side GuideViolations")
  func streamsStructuredOutputStrictPortableAndGuideCheck() async throws {
    let strictTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-structured-stream.sse", chunking: .splitUTF8AndCRLF)
    ])
    let strictModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-test"),
        transport: strictTransport,
      ),
    )

    let strictSession = LanguageModelSession(model: strictModel)
    var partialMerchants: [String] = []
    let stream = strictSession.streamResponse(to: "Parse receipt", generating: ChatReceiptSummary.self)
    for try await partial in stream {
      if let m = partial.content.merchant {
        partialMerchants.append(m)
      }
    }
    let finalSummary = try await stream.collect().content

    #expect(finalSummary.merchant == "Blue Bottle")
    #expect(finalSummary.score == 9)
    #expect(finalSummary.note == nil)
    #expect(!partialMerchants.isEmpty)
    #expect(strictTransport.recordedRequests.count == 1)

    let strictBody = try TestJSON.parse(try #require(strictTransport.recordedRequests[0].body))
    #expect(strictBody["stream"] == .bool(true))
    #expect(strictBody["response_format"]?["json_schema"]?["schema"]?["properties"]?["score"]?["minimum"] != nil)

    // Explicit `.portable` schemaEncoding strips constraint keywords into `description` on first request
    let portableTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-structured-stream.sse", chunking: .whole)
    ])
    let portableModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-test"),
        transport: portableTransport,
      ),
      options: .init(schemaEncoding: .portable),
    )
    let portableResult = try await LanguageModelSession(model: portableModel).respond(
      to: "Parse receipt",
      generating: ChatReceiptSummary.self,
    )
    #expect(portableResult.content.merchant == "Blue Bottle")
    #expect(portableResult.content.score == 9)
    #expect(portableTransport.recordedRequests.count == 1)

    let portableBody = try TestJSON.parse(try #require(portableTransport.recordedRequests[0].body))
    #expect(portableBody["response_format"]?["type"] == .string("json_schema"))
    #expect(portableBody["response_format"]?["json_schema"]?["schema"]?["properties"]?["score"]?["minimum"] == nil)
    let scoreDesc = try #require(
      portableBody["response_format"]?["json_schema"]?["schema"]?["properties"]?["score"]?["description"]?.stringValue
    )
    #expect(scoreDesc.contains("1"))
    #expect(scoreDesc.contains("10"))

    // HTTP 400 schema rejection propagates directly without automatic retry
    let errorTransport = StubHTTPTransport([
      .json(
        statusCode: 400,
        body: #"{"error":{"message":"Unsupported json_schema keyword: minimum is not supported"}}"#,
      )
    ])
    let errorModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-test"),
        transport: errorTransport,
      ),
    )
    do {
      _ = try await LanguageModelSession(model: errorModel).respond(
        to: "Parse receipt",
        generating: ChatReceiptSummary.self,
      )
      Issue.record("Expected HTTP 400 RemoteModelError without automatic fallback")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == 400)
      #expect(errorTransport.recordedRequests.count == 1)
    }

    // Verify client-side GuideViolations throws GeneratedContent.ParsingError even under `.portable`
    let invalidRangeSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"{\\"merchant\\":\\"Cafe\\",\\"score\\":42,\\"note\\":null}"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let violationTransport = StubHTTPTransport([.stream(chunks: [Data(invalidRangeSSE.utf8)])])
    let violationModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-test"),
        transport: violationTransport,
      ),
      options: .init(schemaEncoding: .portable),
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

  @Test(
    "Schema validation and FoundationModels consume the same duplicate tool and output fields",
    arguments: [(true, true), (false, true), (true, false)],
  )
  func duplicateJSONFields(validFirst: (tool: Bool, output: Bool)) async throws {
    let arguments = validFirst.tool ? #"{"item":"tea","item":42}"# : #"{"item":42,"item":"tea"}"#
    let output =
      validFirst.output
      ? #"{"merchant":"Cafe","score":7,"score":99,"note":null}"#
      : #"{"merchant":"Cafe","score":99,"score":7,"note":null}"#
    let args = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
    let content = String(decoding: try JSONEncoder().encode(output), as: UTF8.self)
    let call = #"{"id":"c","function":{"name":"lookup_price","arguments":\#(args)}}"#
    let transport = StubHTTPTransport([
      .json(body: #"{"choices":[{"message":{"tool_calls":[\#(call)]},"finish_reason":"tool_calls"}]}"#),
      .json(body: #"{"choices":[{"message":{"content":\#(content)},"finish_reason":"stop"}]}"#),
    ])
    let tool = ParallelPriceTool()
    let model = OpenAIChatCompletionsModel(
      id: "test", endpoint: .init(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: transport),
    )
    let session = LanguageModelSession(model: model, tools: [tool])
    do {
      let response = try await session.respond(to: "Price tea", generating: ChatReceiptSummary.self)
      #expect(validFirst.tool && validFirst.output)
      #expect(response.content.score == 7)
    } catch let error as GeneratedContent.ParsingError {
      #expect(!validFirst.tool || !validFirst.output)
      #expect(error.debugDescription.contains(validFirst.tool ? "$.score" : "$.item"))
    }
    #expect(tool.calls.withLock { $0 } == (validFirst.tool ? ["tea"] : []))
  }

  @Test("Explicit schemaEncoding .jsonObject strips Markdown fences and does not suppress free-text streaming")
  func explicitJSONObjectStripsFencesAndStreamsFreeText() async throws {
    let fencedSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"```json\\n{\\"merchant\\":\\"Roastery\\",\\"score\\":7,\\"note\\":\\"ok\\"}\\n```"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let freeTextSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Hello "},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"content":"world"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(fencedSSE.utf8)]),
      .stream(chunks: [Data(freeTextSSE.utf8)]),
    ])
    let model = OpenAIChatCompletionsModel(
      id: "legacy-model",
      endpoint: .init(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        authentication: .apiKey("sk-test"),
        transport: transport,
      ),
      options: .init(schemaEncoding: .jsonObject),
    )
    let session = LanguageModelSession(model: model)
    let parsed = try await session.respond(to: "Extract", generating: ChatReceiptSummary.self)
    #expect(parsed.content.merchant == "Roastery")
    #expect(parsed.content.score == 7)
    #expect(transport.recordedRequests.count == 1)

    let req1 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(req1["response_format"]?["type"] == .string("json_object"))

    // Free-text turn on the same `.jsonObject` model MUST still stream text deltas normally.
    var partials: [String] = []
    for try await partial in session.streamResponse(to: "Say hello") {
      partials.append(partial.content)
    }
    #expect(partials.last == "Hello world")
    #expect(partials.count >= 2)
  }

  @Test("Explicit schemaEncoding .jsonObject allows omitting optional properties while enforcing @Guide constraints")
  func explicitJSONObjectAllowsOmittedOptionalAndEnforcesGuides() async throws {
    let omittedOptionalSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"{\\"merchant\\":\\"Roastery\\",\\"score\\":7}"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let passTransport = StubHTTPTransport([.stream(chunks: [Data(omittedOptionalSSE.utf8)])])
    let passModel = OpenAIChatCompletionsModel(
      id: "legacy-model",
      endpoint: .init(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        authentication: .apiKey("sk-test"),
        transport: passTransport,
      ),
      options: .init(schemaEncoding: .jsonObject),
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
    let failTransport = StubHTTPTransport([.stream(chunks: [Data(invalidGuideSSE.utf8)])])
    let failModel = OpenAIChatCompletionsModel(
      id: "legacy-model",
      endpoint: .init(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        authentication: .apiKey("sk-test"),
        transport: failTransport,
      ),
      options: .init(schemaEncoding: .jsonObject),
    )
    let failSession = LanguageModelSession(model: failModel)
    do {
      _ = try await failSession.respond(to: "Extract", generating: ChatReceiptSummary.self)
      Issue.record("Expected GeneratedContent.ParsingError when @Guide range is violated")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains("99"))
    }
  }

  @Test(
    "Validation failures report final Chat usage, not an early estimate or placeholder",
    arguments: ["null", "{}", #"{"prompt_tokens":15}"#], [(true, true), (true, false), (false, false)],
  )
  func tokenUsageObserverReportsUsageOnParsingError(_ preliminary: String, scenario: (Bool, Bool)) async throws {
    let (requestUsage, onFinish) = scenario
    let invalidSSE = """
      data: {"choices":[{"delta":{}}],"usage":\(onFinish ? "null" : preliminary)}

      data: {"choices":[{"index":0,"delta":{"content":"{\\"merchant\\":\\"Cafe\\",\\"score\\":99}"},"finish_reason":"stop"}],"usage":\(onFinish ? preliminary : "null")}

      data: {"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":34,"prompt_tokens_details":{"cached_tokens":40},"completion_tokens_details":{"reasoning_tokens":12}}}

      data: [DONE]

      """
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let transport = StubHTTPTransport([.stream(chunks: [Data(invalidSSE.utf8)])])
    let model = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey("sk-test"), transport: transport),
      options: .init(includesStreamUsage: requestUsage),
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
    let model = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey("sk-img"), transport: transport),
      options: .init(imageEncoding: ImageEncoding(format: .jpeg(quality: 0.8), maxLongEdge: 16)),
    )

    let cgImage = try makeSampleCGImage(width: 64, height: 32)
    let session = LanguageModelSession(model: model)
    let prompt = Prompt {
      "Describe this image."
      Attachment(cgImage).label("Receipt photo")
    }
    let reply = try await session.respond(to: prompt)
    #expect(reply.content == "Looks like a blue rectangle.")

    #expect(transport.recordedRequests.count == 1)

    let reqBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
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
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-img"),
        transport: pngTransport,
      ),
      options: .init(imageEncoding: .losslessPNG),
    )
    _ = try await LanguageModelSession(model: pngModel).respond(to: prompt)
    let pngReqBody = try TestJSON.parse(try #require(pngTransport.recordedRequests[0].body))
    let pngUserMsg = try #require(
      pngReqBody["messages"]?.arrayValue?.first(where: { $0["role"] == .string("user") })?.objectValue)
    let pngParts = try #require(pngUserMsg["content"]?.arrayValue)
    let pngImageURL = try #require(pngParts[2]["image_url"]?["url"]?.stringValue)
    #expect(pngImageURL.hasPrefix("data:image/png;base64,"))

    // Reject attachment inside instructions with zero network calls
    let rejectTransport = StubHTTPTransport([])
    let rejectModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-img"),
        transport: rejectTransport,
      ),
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

    if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
      #expect(try await model.supportsDataAttachmentType(.jpeg) == true)
      #expect(try await model.supportsDataAttachmentType(.pdf) == false)
    }
  }

  @Test(
    "Encodes opt-in OS 27.2 PDF prompts as Chat Completions file parts, keeps PDF-only multimodal, and rejects invalid cases"
  )
  func supportsOptInPDFAttachments() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
      return
    }

    let baseURL = RemoteEndpoint.openAIBaseURL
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
    let model = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(baseURL: baseURL, authentication: .apiKey("sk-chat"), transport: transport),
      options: .init(pdfAttachments: .init(maxTotalBytes: pdfBytes.count)),
    )
    #expect(try await model.supportsDataAttachmentType(.pdf) == true)

    let noVisionModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(baseURL: baseURL, authentication: .apiKey("sk-chat")),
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

    #expect(transport.recordedRequests.count == 2)

    let pdfOnlyBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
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

    let mixedBody = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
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
    try await assertPDFRejectionsDispatchZeroRequests(pdfA: pdfBytes, pdfB: pdfBytesB) {
      pdfOptions, caps, transport in
      OpenAIChatCompletionsModel(
        id: "gpt-5.2",
        endpoint: .init(baseURL: baseURL, authentication: .apiKey("sk-chat"), transport: transport),
        options: .init(pdfAttachments: pdfOptions),
        capabilities: caps,
      )
    }
  }

  @Test(
    "Handles Chat Completions refusal, content_filter guardrail, quota 429 vs rate-limit, and Place(index, order) args-before-name"
  )
  func errorMappingsAndToolAssemblerEdgeCases() async throws {
    // 1. Refusal -> LanguageModelError.refusal
    let refusalSSE = """
      data: {"choices":[{"index":0,"delta":{"refusal":"Cannot assist with that."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let refusalModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-test"),
        transport: StubHTTPTransport([.stream(chunks: [Data(refusalSSE.utf8)])]),
      ),
    )
    do {
      _ = try await LanguageModelSession(model: refusalModel).respond(to: "Blocked")
      Issue.record("Expected LanguageModelError.refusal")
    } catch LanguageModelError.refusal(let details) {
      #expect(details.debugDescription.contains("Cannot assist with that."))
    }

    // 2. content_filter -> LanguageModelError.guardrailViolation
    let filterSSE = """
      data: {"choices":[{"index":0,"delta":{},"finish_reason":"content_filter"}]}

      data: [DONE]

      """
    let filterModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-test"),
        transport: StubHTTPTransport([.stream(chunks: [Data(filterSSE.utf8)])]),
      ),
    )
    do {
      _ = try await LanguageModelSession(model: filterModel).respond(to: "Filtered")
      Issue.record("Expected LanguageModelError.guardrailViolation")
    } catch LanguageModelError.guardrailViolation {
      // expected
    }

    // 3. HTTP 429 insufficient_quota -> non-retryable RemoteModelError.quotaExceeded (NEVER retried!)
    let quotaTransport = StubHTTPTransport([
      .json(
        statusCode: 429,
        body: #"{"error":{"code":"insufficient_quota","message":"You exceeded your current quota"}}"#,
      ),
      .json(statusCode: 200, body: #"{}"#),
    ])
    let quotaModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-test"),
        transport: quotaTransport,
      ),
      options: .init(retryPolicy: .init(maxRetries: 2)),
    )
    do {
      _ = try await LanguageModelSession(model: quotaModel).respond(to: "Quota check")
      Issue.record("Expected RemoteModelError.quotaExceeded")
    } catch let error as RemoteModelError {
      #expect(error.isQuotaExhausted == true)
      #expect(quotaTransport.recordedRequests.count == 1)
    }

    // 4. Place(index, order): args arriving BEFORE name, missing id synthesized, colliding index: 0 without id
    let trickyToolSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"item\\":\\"one\\"}"}}]},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"lookup_price"}}]},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"lookup_price","arguments":"{\\"item\\":\\"two\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let doneSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Both priced."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let trickyTransport = StubHTTPTransport([
      .stream(chunks: [Data(trickyToolSSE.utf8)]),
      .stream(chunks: [Data(doneSSE.utf8)]),
    ])
    let trickyModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .init(
        baseURL: RemoteEndpoint.openAIBaseURL,
        authentication: .apiKey("sk-test"),
        transport: trickyTransport,
      ),
    )
    let priceTool = ParallelPriceTool()
    let trickySession = LanguageModelSession(model: trickyModel, tools: [priceTool])
    let trickyReply = try await trickySession.respond(to: "Price both")
    #expect(trickyReply.content == "Both priced.")
    let req2 = try TestJSON.parse(try #require(trickyTransport.recordedRequests[1].body))
    let toolMsgs = (req2["messages"]?.arrayValue ?? []).filter { $0["role"] == .string("tool") }
    #expect(toolMsgs.count == 2)
  }
}
