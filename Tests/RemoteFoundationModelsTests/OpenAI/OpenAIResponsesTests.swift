import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing
import UniformTypeIdentifiers

@Generable
private struct ResponsesReview {
  @Guide(description: "Item title")
  var title: String

  @Guide(description: "Rating 1..5", .range(1...5))
  var rating: Int
}

private struct StockLookupTool: Tool {
  let name = "lookup_stock"
  let description = "Look up stock count for a SKU."

  @Generable
  struct Arguments {
    @Guide(description: "Product SKU")
    var sku: String
  }

  func call(arguments: Arguments) async throws -> String {
    "{\"sku\":\"\(arguments.sku)\",\"inStock\":12}"
  }
}

private struct StockChartTool: Tool {
  let name = "lookup_stock"
  let description = "Return a stock chart for a SKU."

  func call(arguments: StockLookupTool.Arguments) async throws -> Prompt {
    let image = try makeResponsesTestImage()
    return Prompt { Attachment(image) }
  }
}

private func makeResponsesTestImage(width: Int = 32, height: Int = 16) throws -> CGImage {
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
  ctx.setFillColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 1.0)
  ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
  return try #require(ctx.makeImage())
}

@Suite("OpenAIResponsesModel Core, Replay, Commentary & Multimodal")
struct OpenAIResponsesTests {
  @Test("Executor.Configuration includes model options but not endpoint credentials, headers or transport")
  func configurationIsKeylessAndStatelessByDefault() throws {
    let baseURL = RemoteEndpoint.openAIBaseURL
    #expect(baseURL.absoluteString == "https://api.openai.com/v1")
    let defaultOptions = OpenAIResponsesModel.Options.default
    #expect(defaultOptions.reasoningScope == .currentTurn)
    #expect(defaultOptions.structuredOutput == .default)
    #expect(defaultOptions.tools.schema.strict)
    #expect(defaultOptions.imageEncoding == .default)

    let modelA = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-secret-A")),
    )
    let modelB = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(
        baseURL: baseURL,
        authentication: .apiKey("sk-secret-B"),
        extraHeaders: ["X-Trace-ID": "responses"],
        transport: StubHTTPTransport(),
      ),
      options: .default,
      tokenUsageObserver: { _ in },
    )
    let differentModel = OpenAIResponsesModel(
      id: "gpt-5-mini",
      endpoint: modelA.endpoint,
    )
    #expect(modelA.endpoint.baseURL == baseURL)
    #expect(modelA.id == "gpt-5.2")
    #expect(modelA.options == .default)
    #expect(modelA.capabilities.contains(.vision))
    #expect(modelA.capabilities.contains(.guidedGeneration))
    #expect(modelA.capabilities.contains(.reasoning))
    #expect(modelA.capabilities.contains(.toolCalling))
    #expect(modelA.executorConfiguration == modelB.executorConfiguration)
    #expect(modelA.executorConfiguration.hashValue == modelB.executorConfiguration.hashValue)
    #expect(modelA.executorConfiguration != differentModel.executorConfiguration)

    let disabledWatchdog = OpenAIResponsesModel(
      id: modelA.id,
      endpoint: modelA.endpoint,
      options: .init(execution: .init(sseIdleTimeout: nil)),
    )
    #expect(disabledWatchdog.options.execution.sseIdleTimeout == nil)
    #expect(disabledWatchdog.executorConfiguration != modelA.executorConfiguration)
  }

  @Test("Streams Responses with store: false, encrypted reasoning, and no server-state IDs")
  func streamsStatelessResponses() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .splitUTF8AndCRLF)
    ])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(
        authentication: .apiKey("sk-resp-secret"),
        extraHeaders: ["X-Trace-ID": "responses"],
        transport: transport,
      ),
    )
    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    var chunks: [String] = []
    for try await partial in session.streamResponse(to: "Say hi") {
      chunks.append(partial.content)
    }
    #expect(chunks.last == "Hello from Responses! 你好")
    #expect(chunks.count >= 2)
    #expect(session.usage.input.totalTokenCount == 18)
    #expect(session.usage.input.cachedTokenCount == 6)
    #expect(session.usage.output.totalTokenCount == 11)
    #expect(session.usage.output.reasoningTokenCount == 3)

    #expect(transport.recordedRequests.count == 1)
    let req = try #require(transport.recordedRequests.first)
    #expect(req.url.absoluteString == "https://api.openai.com/v1/responses")
    #expect(req.headers["Authorization"] == "Bearer sk-resp-secret")
    #expect(req.headers["X-Trace-ID"] == "responses")
    #expect(req.sensitiveHeaderNames.contains("authorization"))

    let body = try TestJSON.parse(try #require(req.body))
    #expect(body["store"] == .bool(false))
    #expect(body["previous_response_id"] == nil)
    #expect(body["conversation"] == nil)
    #expect(body["include"] == nil)
    #expect(body["instructions"] == .string("Answer concisely."))
    #expect(body["stream"] == .bool(true))
  }

  @Test("Responses terminal frames finish without waiting for socket EOF", arguments: ["completed", "incomplete"])
  func terminalFrameClosesOpenStream(_ status: String) async throws {
    let controller = StubHTTPStreamController()
    let payload =
      #"{"type":"response.\#(status)","response":{"status":"\#(status)","output":[{"type":"message","content":[{"type":"output_text","text":"kept"}]}],"usage":{"input_tokens":12}}}"#
    controller.yield("data: \(payload)\n\n")
    let transport = StubHTTPTransport([.controlledStream(controller: controller)])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(execution: .init(sseIdleTimeout: .milliseconds(250), retryPolicy: .disabled)),
    )
    let response = try await LanguageModelSession(model: model).respond(to: "Hi")
    #expect(response.content == "kept")
    #expect(response.usage.input.totalTokenCount == 12)
    #expect(controller.isCancelled)
  }

  @Test("Throws streamInterrupted when Responses stream emits [DONE] without response.completed or response.incomplete")
  func prematureEOFThrowsStreamInterrupted() async throws {
    let incompleteSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg_1","delta":"Cut off"}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(incompleteSSE.utf8)])])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .apiKey("sk-test"), transport: transport),
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let session = LanguageModelSession(model: model)
    do {
      try await session.respond(to: "Go")
      Issue.record("Expected RemoteModelError.streamInterrupted")
    } catch let error as RemoteModelError {
      if case .streamInterrupted = error {
        // expected
      } else {
        Issue.record("Expected streamInterrupted, got \(error)")
      }
    }
  }

  @Test("Incomplete free-text responses retain the filtered reason outside the default description")
  func incompleteReasonDetail() async throws {
    let reason = "max_output_tokens sample-key https://example.test/info?account=private"
    let transport = StubHTTPTransport([
      .json(body: #"{"status":"incomplete","incomplete_details":{"reason":"\#(reason)"},"output":[]}"#)
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .apiKey("sample-key"), transport: transport),
    )
    do {
      try await LanguageModelSession(model: model).respond(to: "Continue")
      Issue.record("Expected an incomplete response")
    } catch let error as RemoteModelError {
      guard case .streamInterrupted(let detail) = error else { throw error }
      #expect(detail.contains("max_output_tokens"))
      #expect(!detail.contains("sample-key"))
      #expect(!detail.contains("private"))
      #expect(!error.localizedDescription.contains("max_output_tokens"))
    }
  }

  @Test(
    "Requesting encrypted reasoning is independent of tool replay, pruning and origin isolation",
    arguments: [false, true],
  )
  func orderedEncryptedReasoningReplayPruningAndOriginIsolation(requestsEncryptedReasoning: Bool) async throws {
    let round2Answer = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_done","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"12 units in stock."}]}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_2","status":"completed","usage":{"input_tokens":40,"output_tokens":8,"total_tokens":48}}}

      data: [DONE]

      """
    let turn2Answer = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_t2","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"You are welcome."}]}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_3","status":"completed","usage":{"input_tokens":50,"output_tokens":5,"total_tokens":55}}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-reasoning-and-tools.sse", chunking: .splitUTF8AndCRLF),
      .stream(chunks: [Data(round2Answer.utf8)]),
      .stream(chunks: [Data(turn2Answer.utf8)]),
    ])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .apiKey("sk-resp"), transport: transport),
      options: .init(reasoningScope: .currentTurn, requestsEncryptedReasoning: requestsEncryptedReasoning),
    )
    let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
    let turn1 = try await session.respond(to: "Stock for A-42?")
    #expect(turn1.content == "12 units in stock.")

    let turn2 = try await session.respond(to: "Thanks!")
    #expect(turn2.content == "You are welcome.")

    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 3)
    let expectedInclude: TestJSON? = requestsEncryptedReasoning ? .array([.string("reasoning.encrypted_content")]) : nil
    for body in bodies {
      #expect(body["include"] == expectedInclude)
      #expect(body["store"] == .bool(false))
      #expect(body["previous_response_id"] == nil)
      #expect(body["conversation"] == nil)
    }

    // Request 2 (active tool loop): MUST replay encrypted reasoning BEFORE function_call, then function_call_output
    let req2Input = try #require(bodies[1]["input"]?.arrayValue)
    let req2Types = req2Input.compactMap { $0["type"]?.stringValue }
    #expect(req2Types == ["message", "reasoning", "function_call", "function_call_output"])
    #expect(req2Input[1]["id"] == .string("rs_001"))
    #expect(req2Input[1]["encrypted_content"] == .string("enc_blob_xyz"))
    #expect(req2Input[2]["id"] == .string("fc_001"))
    #expect(req2Input[2]["call_id"] == .string("call_resp_1"))
    #expect(req2Input[3]["call_id"] == .string("call_resp_1"))

    // Request 3 (Turn 2 after new prompt): prior-turn reasoning MUST be pruned
    let req3Input = try #require(bodies[2]["input"]?.arrayValue)
    #expect(!req3Input.contains(where: { $0["type"] == .string("reasoning") }))

    // Cross-origin switch (different modelID) with all-turn replay:
    // MUST NOT replay foreign `reasoning` item with `enc_blob_xyz`!
    let foreignTransport = StubHTTPTransport([.stream(chunks: [Data(turn2Answer.utf8)])])
    let foreignModel = OpenAIResponsesModel(
      id: "gpt-5.3",
      endpoint: .openAI(
        authentication: .apiKey("sk-resp"),
        transport: foreignTransport,
      ),
      options: .init(reasoningScope: .allTurns),
    )
    let foreignSession = LanguageModelSession(
      model: foreignModel,
      tools: [StockLookupTool()],
      transcript: session.transcript,
    )
    try await foreignSession.respond(to: "Check again")
    let foreignBody = try TestJSON.parse(try #require(foreignTransport.recordedRequests[0].body))
    let foreignInput = try #require(foreignBody["input"]?.arrayValue)
    #expect(!foreignInput.contains(where: { $0["type"] == .string("reasoning") }))
  }

  @Test("Successive text snapshots supply only the missing suffix of streamed output")
  func completeTextPrefix() async throws {
    let sse = """
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg","delta":"Hel"}

      data: {"type":"response.output_text.done","output_index":0,"item_id":"msg","text":"Hello"}

      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"msg","content":[{"type":"output_text","text":"Hello!"}]}}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"msg","content":[{"type":"output_text","text":"Hello!"}]}]}}

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    let response = try await LanguageModelSession(model: model).respond(to: "Hi")
    #expect(response.content == "Hello!")
  }

  @Test("Late message IDs and extended Unicode clusters keep one complete answer and one replay")
  func lateMessageIdentity() async throws {
    let sse = """
      data: {"type":"response.output_text.delta","output_index":0,"delta":"👩"}

      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"m","role":"assistant","content":[{"type":"output_text","text":"👩‍💻"}]}}

      data: {"type":"response.completed","response":{"status":"completed","output_text":"👩‍💻!"}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Hi")
    #expect(answer.content == "👩‍💻!")
    try await session.respond(to: "Next")
    try #require(transport.recordedRequests.count == 2)
    let replay = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let messages = try #require(replay["input"]?.arrayValue?.filter { $0["role"] == .string("assistant") })
    #expect(messages.count == 1)
    #expect(messages.first?["content"]?[0]?["text"] == .string("👩‍💻!"))
  }

  @Test("Shifted structured output needs an ID on only one side of a snapshot", arguments: [true, false])
  func shiftedMessageIdentity(streamedID: Bool) async throws {
    let deltaID = streamedID ? #""item_id":"m","# : ""
    let finalID = streamedID ? "" : #""id":"m","#
    let sse = """
      data: {"type":"response.output_text.delta","output_index":0,\(deltaID)"delta":"{\\"value\\":1"}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning","id":"r","summary":[]},{"type":"message",\(finalID)"role":"assistant","content":[{"type":"output_text","text":"{\\"value\\":12}"}]}]}}

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    let result = try await LanguageModelSession(model: model).respond(to: "Number", generating: Double.self)
    #expect(result.content == 12)
  }

  @Test("A conflicting completion cannot replace the validated value only in replay")
  func envelopeSnapshotConflict() async throws {
    let events = #"""
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m","phase":"final_answer","delta":"{\"value\":42}"}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"m","phase":"final_answer","content":[{"type":"output_text","text":"{\"value\":99}"}]}]}}

      """#
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(id: "test", endpoint: .openAI(authentication: .none, transport: transport))
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Number", generating: Double.self)
    #expect(answer.content == 42)
    try await session.respond(to: "Next")
    let body = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let replay = try #require(body["input"]?.arrayValue?.first { $0["id"] == .string("m") })
    #expect(replay["content"]?[0]?["text"] == .string("42"))
  }

  @Test("Late suffixes and overlapping anonymous prefixes keep replay snapshots paired", arguments: [true, false])
  func replayAfterLateSuffix(overlap: Bool) async throws {
    let named = """
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"a","delta":"Hel"}

      data: {"type":"response.output_text.delta","output_index":1,"item_id":"b","delta":"World"}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"a","role":"assistant","content":[{"type":"output_text","text":"Hello"}]},{"type":"message","id":"b","role":"assistant","content":[{"type":"output_text","text":"World"}]}]}}

      """
    let anonymous = """
      data: {"type":"response.output_text.delta","output_index":0,"delta":"Hello"}

      data: {"type":"response.output_text.delta","output_index":1,"delta":"He"}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning","id":"r"},{"type":"message","id":"a","role":"assistant","content":[{"type":"output_text","text":"Hello!"}]},{"type":"message","id":"b","role":"assistant","content":[{"type":"output_text","text":"Help"}]}]}}

      """
    let sse = overlap ? anonymous : named
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    let session = LanguageModelSession(model: model)
    try await session.respond(to: "Hi")
    try await session.respond(to: "Next")
    try #require(transport.recordedRequests.count == 2)
    let body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let messages = try #require(body["input"]?.arrayValue?.filter { $0["role"] == .string("assistant") })
    #expect(messages.compactMap { $0["id"]?.stringValue } == ["a", "b"])
    let expected = overlap ? ["Hello!", "Help"] : ["Hello", "World"]
    #expect(messages.compactMap { $0["content"]?[0]?["text"]?.stringValue } == expected)
  }

  @Test(
    "Partial snapshots respect order, IDs and inserted reasoning",
    arguments: ["mixed", "anonymous", "extra", "empty"],
  )
  func orderedOverlappingMessages(_ variant: String) async throws {
    let firstID = variant == "mixed" ? #""item_id":"a","# : ""
    let snapshotID = variant == "mixed" || variant == "empty" ? "" : #""id":"a","#
    let first = variant == "mixed" ? "Hello!" : "Hello Alice"
    let second = variant == "mixed" ? "Hello" : "Hello Bob"
    let initial =
      variant == "empty"
      ? #"{"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"a","content":[]}}"#
      : #"{"type":"response.output_text.delta","output_index":0,\#(firstID)"delta":"He"}"#
    let secondID = variant == "empty" ? #""item_id":"b","# : ""
    let extra =
      variant == "extra" ? #",{"type":"message","id":"c","content":[{"type":"output_text","text":"Hey"}]}"# : ""
    let sse = """
      data: \(initial)

      data: {"type":"response.output_text.delta","output_index":1,\(secondID)"delta":"Hello"}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning","id":"r","encrypted_content":"opaque","summary":[]},{"type":"message",\(snapshotID)"content":[{"type":"output_text","text":"\(first)"}]},{"type":"message","id":"b","content":[{"type":"output_text","text":"\(second)"}]}\(extra)]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(reasoningScope: .allTurns),
    )
    let session = LanguageModelSession(model: model)
    try await session.respond(to: "First")
    try await session.respond(to: "Next")
    try #require(transport.recordedRequests.count == 2)
    let replay = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let items = try #require(replay["input"]?.arrayValue?.filter { $0["role"] != .string("user") })
    let expectedIDs = ["r", "a", "b"] + (variant == "extra" ? ["c"] : [])
    let expectedTexts = [first, second] + (variant == "extra" ? ["Hey"] : [])
    #expect(items.compactMap { $0["id"]?.stringValue } == expectedIDs)
    #expect(items.compactMap { $0["content"]?[0]?["text"]?.stringValue } == expectedTexts)
  }

  private static let outputFormats: [OpenAIStructuredOutput] = [
    .default, .jsonSchema(.init(constraintEncoding: .descriptionHints)),
    .jsonSchema(.init(strict: false)), .jsonSchema(.init(strict: false, constraintEncoding: .descriptionHints)),
    .jsonObject,
  ]

  @Test(
    "Guided generation combines split strings but replays individual ordered items",
    arguments: outputFormats, ["buffered", "stream", "late"],
  )
  func combinedJSONReplay(_ outputFormat: OpenAIStructuredOutput, delivery: String) async throws {
    let output = #"""
      [
        {"type":"message","role":"assistant","id":"note","phase":"commentary","content":[{"type":"output_text","text":"Checking"}]},
        {"type":"message","role":"assistant","id":"m1","phase":"final_answer","content":[{"type":"output_text","text":"{\"title\":\"Te"}]},
        {"type":"reasoning","id":"r","summary":[],"encrypted_content":"opaque"},
        {"type":"message","role":"assistant","id":"m2","phase":"final_answer","content":[{"type":"output_text","text":"a\",\"rating\":4}"}]}
      ]
      """#.replacingOccurrences(of: "\n", with: "")
    let first = #"{"status":"completed","output":\#(output)}"#
    let prefix = delivery == "late" ? "T" : "Te"
    let event = #"""
      data: {"type":"response.output_text.delta","output_index":1,"item_id":"m1","phase":"final_answer","delta":"{\"title\":\"\#(prefix)"}

      data: {"type":"response.output_text.delta","output_index":3,"item_id":"m2","phase":"final_answer","delta":"a\",\"rating\":4}"}

      data: {"type":"response.completed","response":\#(first)}

      """#
    let transport = StubHTTPTransport([
      delivery == "buffered" ? .json(body: first) : .stream(chunks: [Data(event.utf8)]),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let options = OpenAIResponsesModel.Options(structuredOutput: outputFormat, reasoningScope: .allTurns)
    let session = LanguageModelSession(model: OpenAIResponsesModel(id: "test", endpoint: endpoint, options: options))
    let review = try await session.streamResponse(to: "Review", generating: ResponsesReview.self).collect()
    #expect(review.content.title == "Tea")
    #expect(review.content.rating == 4)
    let history = session.transcript
    #expect(history.count { if case .response = $0 { true } else { false } } == 1)
    try await session.respond(to: "Next")
    let other = OpenAIResponsesModel(id: "other", endpoint: endpoint, options: options)
    try await LanguageModelSession(model: other, transcript: history).respond(to: "Next")
    let requests = transport.recordedRequests
    try #require(requests.count == 3)
    let same = try TestJSON.parse(try #require(requests[1].body))
    let items = try #require(same["input"]?.arrayValue?.filter { $0["role"] != .string("user") })
    #expect(try items == TestJSON.parse(Data(output.utf8)).arrayValue)
    let foreign = try TestJSON.parse(try #require(requests[2].body))
    let visible = try #require(foreign["input"]?.arrayValue?.filter { $0["role"] != .string("user") })
    try #require(visible.count == 1)
    #expect(visible[0]["id"] == nil)
    let text = try #require(visible[0]["content"]?[0]?["text"]?.stringValue)
    #expect(try TestJSON.parse(Data(text.utf8)) == .object(["title": .string("Tea"), "rating": .integer(4)]))
  }

  @Test("Replay retains an empty message whose ID appears only in output_item.added")
  func addedOnlyEmptyMessage() async throws {
    let events = """
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"empty","role":"assistant","content":[]}}

      data: {"type":"response.output_text.delta","output_index":1,"item_id":"visible","delta":"OK"}

      data: {"type":"response.completed","response":{"status":"completed"}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(id: "test", endpoint: .openAI(authentication: .none, transport: transport))
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "First")
    #expect(answer.content == "OK")
    try await session.respond(to: "Next")
    let replay = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let messages = try #require(replay["input"]?.arrayValue?.filter { $0["role"] == .string("assistant") })
    #expect(messages.compactMap { $0["id"]?.stringValue } == ["empty", "visible"])
    #expect(messages.first?["content"] == .array([]))
  }

  @Test("JSON replay keeps tool-round messages once even if the first parallel call is pruned")
  func combinedJSONToolRound() async throws {
    let call = #"""
      {"status":"completed","output":[
        {"type":"message","role":"assistant","id":"m","content":[{"type":"output_text","text":"Checking stock"}]},
        {"type":"message","role":"assistant","id":"empty","status":"completed","content":[{"type":"output_text","text":""}]},
        {"type":"function_call","id":"f","call_id":"c","name":"lookup_stock","arguments":"{\"sku\":\"TEA\"}"},
        {"type":"function_call","id":"f2","call_id":"c2","name":"lookup_stock","arguments":"{\"sku\":\"CAFE\"}"}
      ]}
      """#
    let events = #"""
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"a","delta":"{\"title\":\"Tea\","}

      data: {"type":"response.output_text.delta","output_index":1,"delta":"\"rating\":4}"}

      data: {"type":"response.completed","response":{"status":"completed"}}

      """#
    let transport = StubHTTPTransport([
      .json(body: call), .stream(chunks: [Data(events.utf8)]),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(structuredOutput: .jsonObject),
    )
    let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
    let answer = try await session.respond(to: "Review", generating: ResponsesReview.self)
    #expect(answer.content.rating == 4)
    let partial = Transcript(
      entries: session.transcript.filter { entry in
        if case .toolOutput(let output) = entry { return output.id != "c" }
        return true
      })
    try await LanguageModelSession(model: model, transcript: partial).respond(to: "Next")
    let requests = transport.recordedRequests
    try #require(requests.count == 3)
    let toolRound = try TestJSON.parse(try #require(requests[1].body))
    #expect(toolRound["input"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["m", "empty", "f", "f2"])
    let followUp = try TestJSON.parse(try #require(requests[2].body))
    let items = try #require(followUp["input"]?.arrayValue)
    #expect(items.compactMap { $0["id"]?.stringValue } == ["m", "empty", "f2", "a"])
    #expect(items.compactMap { $0["call_id"]?.stringValue } == ["c2", "c2"])
    let messages = items.filter { $0["role"] == .string("assistant") }
    #expect(
      messages.compactMap { $0["content"]?[0]?["text"]?.stringValue } == [
        "Checking stock", "", #"{"title":"Tea","#, #""rating":4}"#,
      ])
  }

  @Test(
    "Only displayed structured fragments survive pruning every tool call",
    arguments: [OpenAIConstraintEncoding.keywords, .descriptionHints], ["final_answer", "commentary"],
  )
  func displayedFragmentsAfterToolPruning(_ encoding: OpenAIConstraintEncoding, phase: String) async throws {
    let first = phase == "final_answer" ? #"{\"value\":1"# : "1"
    let second = phase == "final_answer" ? "2}" : "2"
    let round = #"""
      {"status":"completed","output_text":"\#(first)\#(second)","output":[
        {"type":"message","id":"first","phase":"\#(phase)","content":[{"type":"output_text","text":"\#(first)"}]},
        {"type":"message","id":"second","phase":"\#(phase)","content":[{"type":"output_text","text":"\#(second)"}]},
        {"type":"function_call","id":"fc","call_id":"c","name":"lookup_stock","arguments":"{\"sku\":\"TEA\"}"}
      ]}
      """#
    let transport = StubHTTPTransport([
      .json(body: round), .json(body: #"{"status":"completed","output_text":"{\"value\":42}"}"#),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(structuredOutput: .jsonSchema(.init(constraintEncoding: encoding))),
    )
    let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
    try await session.respond(to: "Stock", generating: Double.self)
    let interrupted = Transcript(
      entries: session.transcript.prefix { entry in
        if case .toolOutput = entry { return false }
        return true
      })
    try await LanguageModelSession(model: model, transcript: interrupted).respond(to: "Next")

    let requests = transport.recordedRequests
    try #require(requests.count == 3)
    let paired = try TestJSON.parse(try #require(requests[1].body))
    #expect(paired["input"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["first", "second", "fc"])
    let replay = try TestJSON.parse(try #require(requests[2].body))
    let items = try #require(replay["input"]?.arrayValue?.filter { $0["role"] != .string("user") })
    if phase == "final_answer" {
      #expect(items.compactMap { $0["id"]?.stringValue } == ["first", "second"])
      #expect(items.compactMap { $0["content"]?[0]?["text"]?.stringValue }.joined() == "12")
    } else {
      #expect(items.isEmpty)
    }
  }

  @Test(
    "Late structured tool-round snapshots correct transcript and cross-model visible order",
    arguments: outputFormats,
  )
  func lateStructuredToolRound(_ outputFormat: OpenAIStructuredOutput) async throws {
    let wrapped =
      switch outputFormat {
      case .jsonSchema(let schema, true): schema.strict
      default: false
      }
    let prefix = wrapped ? #"{\"value\":"# : ""
    let suffix = wrapped ? "}" : ""
    let events = """
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"a","phase":"final_answer","delta":"\(prefix)1"}

      data: {"type":"response.output_text.delta","output_index":1,"item_id":"b","phase":"final_answer","delta":"3\(suffix)"}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"a","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"\(prefix)12"}]},{"type":"message","id":"b","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"3\(suffix)"}]},{"type":"function_call","id":"fc","call_id":"c","name":"lookup_stock","arguments":"{\\"sku\\":\\"TEA\\"}"}]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]),
      .json(body: #"{"status":"completed","output_text":"\#(prefix)42\#(suffix)"}"#),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let options = OpenAIResponsesModel.Options(structuredOutput: outputFormat)
    let model = OpenAIResponsesModel(id: "test", endpoint: endpoint, options: options)
    let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
    let answer = try await session.streamResponse(to: "Stock", generating: Double.self).collect()
    #expect(answer.content == 42)
    let history = session.transcript
    let beforeTools = history.prefix { if case .toolCalls = $0 { false } else { true } }
    let displayed = beforeTools.compactMap { entry -> String? in
      guard case .response(let response) = entry else { return nil }
      return response.segments.compactMap { segment -> String? in
        switch segment {
        case .text(let text): return text.content
        case .structure(let structure): return structure.content.jsonString
        default: return nil
        }
      }.joined()
    }
    #expect(displayed == (outputFormat == .jsonObject ? [] : ["123"]))
    try await session.respond(to: "Next")
    let other = OpenAIResponsesModel(id: "other", endpoint: endpoint, options: options)
    try await LanguageModelSession(model: other, transcript: history).respond(to: "Next")

    let requests = transport.recordedRequests
    try #require(requests.count == 4)
    for index in [1, 2] {
      let replay = try TestJSON.parse(try #require(requests[index].body))
      let items = try #require(replay["input"]?.arrayValue)
      let messages = items.filter { $0["id"] == .string("a") || $0["id"] == .string("b") }
      #expect(messages.compactMap { $0["id"]?.stringValue } == ["a", "b"])
      #expect(messages.compactMap { $0["content"]?[0]?["text"]?.stringValue } == ["12", "3"])
      #expect(items.compactMap { $0["call_id"]?.stringValue } == ["c", "c"])
    }
    let foreign = try TestJSON.parse(try #require(requests[3].body))
    let visible = try #require(foreign["input"]?.arrayValue?.filter { $0["role"] == .string("assistant") })
    #expect(visible.first?["content"]?[0]?["text"]?.stringValue == (outputFormat == .jsonObject ? "42" : "123"))
    #expect(visible.allSatisfy { $0["id"] == nil })
  }

  @Test("A late envelope prefix preserves the tool-round answer in both replay paths", arguments: [true, false])
  func heldToolEnvelope(latePhase: Bool) async throws {
    let phase = latePhase ? "" : #""phase":"final_answer","#
    let prefix = latePhase ? #"{\"value\":1"# : #"{\"value\""#
    let events = #"""
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"a",\#(phase)"delta":"\#(prefix)"}

      data: {"type":"response.output_text.delta","output_index":1,"item_id":"b","phase":"final_answer","delta":"2}"}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"a","phase":"final_answer","content":[{"type":"output_text","text":"{\"value\":1"}]},{"type":"message","id":"b","phase":"final_answer","content":[{"type":"output_text","text":"2}"}]},{"type":"function_call","id":"fc","call_id":"c","name":"lookup_stock","arguments":"{\"sku\":\"TEA\"}"}]}}

      """#
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]), .json(body: #"{"status":"completed","output_text":"{\"value\":42}"}"#),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let model = OpenAIResponsesModel(id: "test", endpoint: endpoint)
    let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
    let result = try await session.respond(to: "Stock", generating: Double.self)
    #expect(result.content == 42)
    let followUp = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let items = try #require(followUp["input"]?.arrayValue)
    #expect(items.compactMap { $0["id"]?.stringValue } == ["a", "b", "fc"])
    let assistant = items.filter { $0["role"] == .string("assistant") }
    #expect(assistant.compactMap { $0["content"]?[0]?["text"]?.stringValue } == ["1", "2"])

    let other = OpenAIResponsesModel(id: "other", endpoint: endpoint)
    try await LanguageModelSession(model: other, transcript: session.transcript).respond(to: "Next")
    let replay = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let visible = try #require(replay["input"]?.arrayValue?.filter { $0["role"] == .string("assistant") })
    #expect(visible.compactMap { $0["content"]?[0]?["text"]?.stringValue } == ["12", "42"])
  }

  @Test("Responses drops citations only from replay parts changed by envelope removal")
  func envelopeReplayCitations() async throws {
    let first = #"""
      {"status":"completed","output":[
        {"type":"message","id":"a","content":[
          {"type":"output_text","text":"{\"value\":[\"red\",","annotations":[{"type":"url_citation","start_index":11,"end_index":14,"url":"https://example.test/red"}]}]},
        {"type":"message","id":"b","content":[
          {"type":"output_text","text":"\"blue\"","annotations":[{"type":"url_citation","start_index":1,"end_index":5,"url":"https://example.test/blue"}]},
          {"type":"text","text":",\"green\"]}","annotations":[{"type":"url_citation","start_index":2,"end_index":7,"url":"https://example.test/green"}]}]}
      ]}
      """#
    let transport = StubHTTPTransport([.json(body: first), try .sseFixture(named: "openai-responses-basic-stream.sse")])
    let model = OpenAIResponsesModel(id: "test", endpoint: .openAI(authentication: .none, transport: transport))
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Colors", generating: [String].self)
    #expect(answer.content == ["red", "blue", "green"])
    try await session.respond(to: "Next")
    let replay = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let messages = try #require(replay["input"]?.arrayValue?.filter { $0["role"] == .string("assistant") })
    let parts = messages.flatMap { $0["content"]?.arrayValue ?? [] }
    #expect(parts.compactMap { $0["text"]?.stringValue } == [#"["red","#, #""blue""#, #","green"]"#])
    let original = try TestJSON.parse(Data(first.utf8))
    let unchanged = try #require(original["output"]?[1]?["content"]?[0]?["annotations"])
    #expect(parts.map { $0["annotations"] } == [nil, unchanged, nil])
  }

  @Test(
    "Replayed assistant messages reject files and images without vision",
    arguments: [true, false],
  )
  func rejectReplayAttachments(held: Bool) async throws {
    let attachment =
      held
      ? #"{"type":"input_file","filename":"report.pdf","file_data":"data:application/pdf;base64,JVBERi0="}"#
      : #"{"type":"input_image","image_url":"data:image/png;base64,AQID"}"#
    let first = """
      {"status":"completed","output":[
        {"type":"message","id":"m1","phase":"commentary","content":[{"type":"output_text","text":"Note"},\(attachment)]},
        {"type":"message","id":"m2","content":[{"type":"output_text","text":"12"}]}
      ]}
      """
    let transport = StubHTTPTransport([.json(body: first)])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(structuredOutput: .jsonObject),
    )
    let session = LanguageModelSession(model: model)
    if held {
      try await session.respond(to: "Number", generating: Double.self)
    } else {
      try await session.respond(to: "Chart")
    }
    let restricted = OpenAIResponsesModel(
      id: model.id,
      endpoint: .openAI(
        authentication: .apiKey {
          Issue.record("Disallowed replay must fail before authentication")
          throw CancellationError()
        },
        transport: transport,
      ),
      support: held ? .init(fileInputs: [.document(.pdf)]) : .init(capabilities: []),
    )
    do {
      try await LanguageModelSession(model: restricted, transcript: session.transcript).respond(to: "Continue")
      Issue.record("Expected unsupported replay content")
    } catch LanguageModelError.unsupportedTranscriptContent(let details) {
      #expect(details.unsupportedContent.count == 1)
    }
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Held and visible Responses citations replay the complete provider URL")
  func replayCitationURLs() async throws {
    let url = "https://reader@docs.example.test/guide?page=2&part=A%2BB#fees"
    let citation = #"{"type":"url_citation","url":"\#(url)"}"#
    let first = """
      {"status":"completed","output":[
        {"type":"message","id":"m1","phase":"commentary","content":[{"type":"output_text","text":"Note","annotations":[\(citation)]}]},
        {"type":"message","id":"m2","content":[{"type":"output_text","text":"12","annotations":[\(citation)]}]}
      ]}
      """
    let transport = StubHTTPTransport([.json(body: first), try .sseFixture(named: "openai-responses-basic-stream.sse")])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(structuredOutput: .jsonObject),
    )
    let session = LanguageModelSession(model: model)
    try await session.respond(to: "Number", generating: Double.self)
    try await session.respond(to: "Next")
    let replay = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let urls = replay["input"]?.arrayValue?.compactMap { $0["content"]?[0]?["annotations"]?[0]?["url"]?.stringValue }
    #expect(urls == [url, url])
  }

  @Test("Responses replays streamed citations by message and part when the final snapshot omits annotations")
  func streamedCitations() async throws {
    let note = "https://example.test/notes?page=2#fees"
    let answer = "https://example.test/data?part=A%2BB"
    let events = """
      data: {"type":"response.output_text.delta","item_id":"n","output_index":0,"phase":"commentary","delta":"Note"}

      data: {"type":"response.output_text.annotation.added","output_index":0,"item_id":"n","content_index":0,"annotation_index":0,"annotation":{"type":"url_citation","url":"\(note)"}}

      data: {"type":"response.content_part.done","output_index":1,"item_id":"a","content_index":0,"part":{"type":"output_text","text":"0","annotations":[{"type":"url_citation","url":"https://example.test/obsolete"}]}}

      data: {"type":"response.output_item.done","output_index":1,"item":{"type":"message","id":"a","phase":"final_answer","content":[{"type":"output_text","text":"1"},{"type":"output_text","text":"2","annotations":[{"type":"url_citation","url":"\(answer)"}]}]}}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"n","phase":"commentary","content":[{"type":"output_text","text":"Note","annotations":null}]},{"type":"message","id":"a","phase":"final_answer","content":[{"type":"output_text","text":"1"},{"type":"output_text","text":"2"}]}]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(structuredOutput: .jsonObject),
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "Number", generating: Double.self)
    #expect(response.content == 12)
    try await session.respond(to: "Next")
    let replay = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let messages = try #require(replay["input"]?.arrayValue?.filter { $0["role"] == .string("assistant") })
    let parts = messages.flatMap { $0["content"]?.arrayValue ?? [] }
    #expect(parts.map { $0["annotations"]?[0]?["url"]?.stringValue } == [note, nil, answer])
  }

  @Test(
    "Mixed text indices do not duplicate a completed part",
    arguments: ["aggregate", "start", "stop", "empty", "implicit"],
  )
  func mixedTextIndices(_ variant: String) async throws {
    let first = variant == "empty" ? "" : "1"
    let boundary =
      switch variant {
      case "implicit": ""
      case "empty": #"{"type":"response.output_text.done","item_id":"m","content_index":0,"text":""}"#
      case "stop":
        #"{"type":"response.content_part.done","item_id":"m","content_index":0,"part":{"type":"output_text","text":"1"}}"#
      default:
        #"{"type":"response.content_part.added","item_id":"m","content_index":1,"part":{"type":"output_text","text":""}}"#
      }
    let second = variant == "aggregate" ? #""content_index":1,"# : ""
    let done =
      switch variant {
      case "aggregate": #"{"type":"response.output_text.done","item_id":"m","text":"12"}"#
      case "start", "empty", "implicit":
        #"{"type":"response.output_text.done","item_id":"m","content_index":1,"text":"2"}"#
      default:
        #"{"type":"response.content_part.done","item_id":"m","content_index":1,"part":{"type":"output_text","text":"2"}}"#
      }
    let events = """
      data: {"type":"response.output_text.delta","item_id":"m","content_index":0,"delta":"\(first)"}

      \(boundary.isEmpty ? "" : "data: \(boundary)")

      data: {"type":"response.output_text.delta","item_id":"m",\(second)"delta":"2"}

      data: \(done)

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"m","content":[{"type":"output_text","text":"\(first)"},{"type":"output_text","text":"2"}]}]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(structuredOutput: .jsonObject),
    )
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Number", generating: Double.self)
    #expect(answer.content == (variant == "empty" ? 2 : 12))
    try await session.respond(to: "Continue")
    let replay = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let message = try #require(replay["input"]?.arrayValue?.first { $0["id"] == .string("m") })
    #expect(message["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue } == [first, "2"])
  }

  @Test("Completed parts disambiguate anonymous prefixes before terminal matching", arguments: [true, false])
  func completedPartIdentity(shifted: Bool) async throws {
    let terminal =
      shifted
      ? #"""
      data: {"type":"response.completed","response":{"status":"completed","output_text":"12","output":[{"type":"reasoning","id":"r"},{"type":"message","id":"m","content":[{"type":"output_text","text":"1"}]}]}}
      """#
      : #"""
      data: {"type":"response.output_text.delta","output_index":1,"delta":"13"}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"second","content":[{"type":"output_text","text":"13"}]}]}}
      """#
    let events = """
      data: {"type":"response.output_text.delta","output_index":0,"delta":"1"}

      data: {"type":"response.content_part.done","output_index":0,"content_index":0,"part":{"type":"output_text","text":"12"}}

      \(terminal)

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(events.utf8)])])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(structuredOutput: .jsonObject),
    )
    let answer = try await LanguageModelSession(model: model).respond(to: "Number", generating: Double.self)
    #expect(answer.content == (shifted ? 12 : 1213))
  }

  @Test("An aggregate repeating commentary is not an answer", arguments: ["Check", "Checking"])
  func completedCommentaryBeforeTool(aggregate: String) async throws {
    let events = #"""
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"n","phase":"commentary","delta":"Check"}

      data: {"type":"response.content_part.done","output_index":0,"item_id":"n","content_index":0,"part":{"type":"output_text","text":"Checking"}}

      data: {"type":"response.completed","response":{"status":"completed","output_text":"\#(aggregate)","output":[{"type":"message","id":"n","phase":"commentary","content":[{"type":"output_text","text":"Check"}]},{"type":"function_call","id":"f","call_id":"c","name":"lookup_stock","arguments":"{\"sku\":\"TEA\"}"}]}}

      """#
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]),
      .json(body: #"{"status":"completed","output_text":"{\"value\":42}"}"#),
    ])
    let model = OpenAIResponsesModel(id: "test", endpoint: .openAI(authentication: .none, transport: transport))
    let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
    let answer = try await session.respond(to: "Stock", generating: Double.self)
    #expect(answer.content == 42)
    let replay = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let note = try #require(replay["input"]?.arrayValue?.first { $0["id"] == .string("n") })
    #expect(note["content"]?[0]?["text"] == .string("Checking"))
  }

  @Test(
    "Streamed citations survive missing and partial message snapshots",
    arguments: [
      "none", "part", "prefix", "shorter", "partialCitation", "repeatedCitation", "earlyCitation", "layout",
      "implicitPart",
    ],
  )
  func citationOnlyDeltas(_ snapshot: String) async throws {
    let second = snapshot == "part" || snapshot == "implicitPart" ? "he" : "here"
    let index = snapshot == "layout" || snapshot == "implicitPart" ? "" : #""content_index":1,"#
    let early = snapshot == "earlyCitation"
    let secondCitation =
      early
      ? #"{"type":"response.content_part.added","item_id":"m","content_index":1,"part":{"type":"output_text","text":"","annotations":[{"type":"url_citation","url":"https://example.test/b#2"}]}}"#
      : #"{"type":"response.output_text.annotation.added","item_id":"m","content_index":1,"annotation_index":1,"annotation":{"type":"url_citation","url":"https://example.test/b#2"}}"#
    let completion =
      switch snapshot {
      case "part", "implicitPart":
        #"data: {"type":"response.content_part.done","item_id":"m","content_index":1,"part":{"type":"output_text","text":"here"}}"#
      case "partialCitation":
        #"data: {"type":"response.content_part.done","item_id":"m","content_index":1,"part":{"type":"output_text","text":"he","annotations":[{"type":"url_citation","url":"https://example.test/a?x=1"}]}}"#
      case "repeatedCitation":
        #"data: {"type":"response.content_part.done","item_id":"m","content_index":1,"part":{"type":"output_text","text":"here","annotations":[{"type":"url_citation","url":"https://example.test/b#2"}]}}"#
      default: ""
      }
    let firstCitation =
      snapshot == "partialCitation"
      ? ""
      : #"data: {"type":"response.output_text.annotation.added","item_id":"m","content_index":1,"annotation_index":0,"annotation":{"type":"url_citation","url":"https://example.test/a?x=1"}}"#
    let output =
      switch snapshot {
      case "prefix":
        #","output":[{"type":"message","id":"m","content":[{"type":"output_text","text":"Se"}]}]"#
      case "shorter":
        #","output":[{"type":"message","id":"m","content":[{"type":"output_text","text":"See "},{"type":"output_text","text":"he"}]}]"#
      case "layout":
        #","output":[{"type":"message","id":"m","content":[{"type":"output_text","text":"See "},{"type":"output_text","text":"here"}]}]"#
      default: ""
      }
    let events = """
      data: {"type":"response.output_text.delta","item_id":"m","output_index":0,"content_index":0,"delta":"See "}

      \(early ? "data: \(secondCitation)" : "")

      data: {"type":"response.output_text.delta","item_id":"m","output_index":0,\(index)"delta":"\(second)"}

      \(early ? "" : "data: \(secondCitation)")

      \(firstCitation)

      \(completion)

      data: {"type":"response.completed","response":{"status":"completed"\(output)}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(id: "test", endpoint: .openAI(authentication: .none, transport: transport))
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Cite")
    #expect(answer.content == "See here")
    try await session.respond(to: "Continue")
    let replay = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let message = try #require(replay["input"]?.arrayValue?.first { $0["id"] == .string("m") })
    let parts = try #require(message["content"]?.arrayValue)
    #expect(parts.compactMap { $0["text"]?.stringValue } == ["See ", "here"])
    let annotations = try #require(parts.last?["annotations"]?.arrayValue)
    #expect(
      annotations.compactMap { $0["url"]?.stringValue } == ["https://example.test/a?x=1", "https://example.test/b#2"])
  }

  @Test(
    "Responses keeps citation offsets when terminal parts split or join",
    arguments: [true, false], ["here", "here!", "h"],
  )
  func repartitionedCitations(split: Bool, last: String) async throws {
    let deltas =
      split
      ? """
      data: {"type":"response.output_text.delta","item_id":"m","content_index":0,"delta":"See "}

      data: {"type":"response.output_text.delta","item_id":"m","content_index":1,"delta":"here"}
      """
      : #"data: {"type":"response.output_text.delta","item_id":"m","delta":"See here"}"#
    let terminal =
      split
      ? #"[{"type":"output_text","text":"See \#(last)"}]"#
      : #"[{"type":"output_text","text":"See "},{"type":"output_text","text":"\#(last)"}]"#
    let start = split ? 0 : 4
    let citation =
      #"{"type":"url_citation","url":"https://example.test/a?x=1#fees","start_index":\#(start),"end_index":\#(start + 4)}"#
    let events = """
      \(deltas)

      data: {"type":"response.output_text.annotation.added","item_id":"m","content_index":\(split ? 1 : 0),"annotation_index":0,"annotation":\(citation)}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"m","content":\(terminal)}]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(id: "test", endpoint: .openAI(authentication: .none, transport: transport))
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Cite")
    let expected = last == "here!" ? "here!" : "here"
    #expect(answer.content == "See \(expected)")
    try await session.respond(to: "Next")
    let request = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let message = try #require(request["input"]?.arrayValue?.first { $0["id"] == .string("m") })
    let parts = try #require(message["content"]?.arrayValue)
    #expect(parts.compactMap { $0["text"]?.stringValue } == (split ? ["See ", expected] : ["See \(expected)"]))
    #expect(try parts.last?["annotations"]?[0] == TestJSON.parse(Data(citation.utf8)))
  }

  @Test("Refusal snapshots complete the explanation without quoting it in a diagnostic", arguments: [true, false])
  func refusalSnapshot(item: Bool) async throws {
    let explanation = "Declined: https://example.test/notice?page=2#fees"
    let snapshot =
      item
      ? #"{"type":"response.output_item.done","output_index":0,"item":{"type":"message","content":[{"type":"refusal","refusal":"\#(explanation)"}]}}"#
      : #"{"type":"response.refusal.done","output_index":0,"refusal":"\#(explanation)"}"#
    let events = """
      data: {"type":"response.refusal.delta","output_index":0,"delta":"Declined: "}

      data: \(snapshot)

      data: {"type":"response.completed","response":{"status":"completed"}}

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(events.utf8)])])
    let model = OpenAIResponsesModel(id: "test", endpoint: .openAI(authentication: .none, transport: transport))
    do {
      try await LanguageModelSession(model: model).respond(to: "Hello")
      Issue.record("Expected a refusal")
    } catch LanguageModelError.refusal(let details) {
      #expect(try await details.explanation.content == explanation)
      #expect(!details.debugDescription.contains("example.test"))
    }
  }

  @Test("Null argument deltas never allocate a phantom function")
  func ignoresNullArgumentDelta() async throws {
    let sse = """
      data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":null}

      data: {"type":"response.completed","response":{"status":"completed","output_text":"ok"}}

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    let response = try await LanguageModelSession(model: model).respond(to: "Hi")
    #expect(response.content == "ok")
  }

  @Test("Reasoning retains its ID and encrypted content across partial snapshots", arguments: [true, false])
  func encryptedItemBackfill(hasSnapshot: Bool) async throws {
    let event = hasSnapshot ? "done" : "added"
    let output = hasSnapshot ? #"[{"id":"rs_1","type":"reasoning","summary":[]}]"# : "[]"
    let turn = """
      data: {"type":"response.output_item.\(event)","output_index":0,"item":{"id":"rs_1","type":"reasoning","encrypted_content":"opaque","summary":[]}}

      data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","call_id":"call_1","name":"lookup_stock","arguments":"{\\"sku\\":\\"A-42\\"}"}}

      data: {"type":"response.completed","response":{"status":"completed","output":\(output)}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(turn.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    try await LanguageModelSession(model: model, tools: [StockLookupTool()]).respond(to: "Stock?")
    try #require(transport.recordedRequests.count == 2)
    let request = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let replay = try #require(request["input"]?.arrayValue?.first { $0["type"] == .string("reasoning") })
    #expect(replay["id"] == .string("rs_1"))
    #expect(replay["encrypted_content"] == .string("opaque"))
  }

  @Test("Inserted reasoning precedes existing reasoning and held commentary retains its own position")
  func orderedReasoningAndCommentary() async throws {
    let turn = #"""
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"a","delta":"Before"}

      data: {"type":"response.output_item.done","output_index":2,"item":{"id":"r2","type":"reasoning","encrypted_content":"second","summary":[]}}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","phase":"commentary","id":"a","content":[{"type":"output_text","text":"Before"}]},{"type":"reasoning","id":"r1","encrypted_content":"first","summary":[]},{"type":"reasoning","id":"r2","summary":[]},{"type":"message","phase":"commentary","id":"b","content":[{"type":"output_text","text":"After"}]},{"type":"message","phase":"final_answer","id":"final","content":[{"type":"output_text","text":"{\"value\":12}"}]}]}}

      """#
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(turn.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(reasoningScope: .allTurns),
    )
    let session = LanguageModelSession(model: model)
    let result = try await session.respond(to: "Number", generating: Double.self)
    #expect(result.content == 12)
    try await session.respond(to: "Next")
    try #require(transport.recordedRequests.count == 2)
    let next = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let items = try #require(next["input"]?.arrayValue)
    #expect(items.compactMap { $0["id"]?.stringValue } == ["a", "r1", "r2", "b", "final"])
    let final = try #require(items.first { $0["id"] == .string("final") })
    #expect(final["content"]?[0]?["text"] == .string("12"))
  }

  @Test(
    "Only confirmed final-answer deltas commit structured output before completion",
    arguments: [OpenAIConstraintEncoding.keywords, .descriptionHints], [true, false],
  )
  func structuredPhaseBarrier(_ encoding: OpenAIConstraintEncoding, confirmed: Bool) async throws {
    let phase = confirmed ? #""phase":"final_answer","# : ""
    let text = #"{\"value\":1"#
    let sse = """
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"a",\(phase)"content":[]}}

      data: {"type":"response.output_text.delta","output_index":0,"item_id":"a","delta":"\(text)"}

      data: {"type":"response.failed","response":{"status":"failed","error":{"code":503,"message":"Busy"}}}

      """
    let transport = StubHTTPTransport([
      .stream(headers: HTTPHeaders(["Retry-After": "0"]), chunks: [Data(sse.utf8)]),
      .json(body: #"{"status":"completed","output_text":"{\"value\":12}"}"#),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(
        execution: .init(retryPolicy: .init(maxRetries: 1)),
        structuredOutput: .jsonSchema(.init(constraintEncoding: encoding)),
      ),
    )
    let session = LanguageModelSession(model: model)
    do {
      let result = try await session.respond(to: "Number", generating: Double.self)
      #expect(!confirmed)
      #expect(result.content == 12)
    } catch let error as RemoteModelError {
      #expect(confirmed)
      #expect(error.statusCode == 503)
    }
    #expect(transport.recordedRequests.count == (confirmed ? 1 : 2))
  }

  @Test("Suppresses commentary phase messages during structured generation and preserves held commentary for replay")
  func suppressesCommentaryDuringStructuredGeneration() async throws {
    let followUpSSE = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_next","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Follow up ok"}]}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_follow","status":"completed","usage":{"input_tokens":30,"output_tokens":5,"total_tokens":35}}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-commentary-structured.sse", chunking: .splitUTF8AndCRLF),
      .stream(chunks: [Data(followUpSSE.utf8)]),
    ])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .apiKey("sk-resp"), transport: transport),
    )
    let session = LanguageModelSession(model: model)
    let structured = try await session.respond(to: "Review espresso", generating: ResponsesReview.self)
    #expect(structured.content.title == "Espresso")
    #expect(structured.content.rating == 5)

    // Verify Request 1 sent `text.format.type == "json_schema"` with `strict: true`
    let req1 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(req1["text"]?["format"]?["type"] == .string("json_schema"))
    #expect(req1["text"]?["format"]?["strict"] == .bool(true))

    // Verify Turn 2 replays the held commentary message before the final assistant message on same origin
    try await session.respond(to: "Tell me more")
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let req2Input = try #require(req2["input"]?.arrayValue)
    let commentaryItems = req2Input.filter { $0["phase"] == .string("commentary") }
    #expect(commentaryItems.count == 1)
  }

  @Test(
    "Output constraints and JSON object format are independent of non-strict tools"
  )
  func structuredOutputAndNonStrictTools() async throws {
    let validStructuredSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg_1","delta":"{\\"title\\":\\"Latte\\",\\"rating\\":4}"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_ok","status":"completed","usage":{"input_tokens":10,"output_tokens":8,"total_tokens":18}}}

      data: [DONE]

      """
    let hintsTransport = StubHTTPTransport([.stream(chunks: [Data(validStructuredSSE.utf8)])])
    let hintsModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(
        authentication: .apiKey("sk-resp"),
        transport: hintsTransport,
      ),
      options: .init(
        structuredOutput: .jsonSchema(.init(constraintEncoding: .descriptionHints)),
        tools: .init(schema: .init(strict: false)),
      ),
    )
    let session = LanguageModelSession(model: hintsModel, tools: [StockLookupTool()])
    let result = try await session.respond(to: "Rate latte", generating: ResponsesReview.self)
    #expect(result.content.title == "Latte")
    #expect(result.content.rating == 4)
    #expect(hintsTransport.recordedRequests.count == 1)

    let req1 = try TestJSON.parse(try #require(hintsTransport.recordedRequests[0].body))
    let req1Tools = try #require(req1["tools"]?.arrayValue)
    #expect(req1Tools[0]["strict"] == .bool(false))
    #expect(req1["text"]?["format"]?["type"] == .string("json_schema"))
    #expect(req1["text"]?["format"]?["schema"]?["properties"]?["rating"]?["minimum"] == nil)

    let fencedSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg_f","delta":"```json\\n{\\"title\\":\\"Matcha\\",\\"rating\\":5}\\n```"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_t3","status":"completed","usage":{"input_tokens":10,"output_tokens":10,"total_tokens":20}}}

      data: [DONE]

      """
    let jsonObjTransport = StubHTTPTransport([.stream(chunks: [Data(fencedSSE.utf8)])])
    let jsonObjModel = OpenAIResponsesModel(
      id: "proxy-model",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        authentication: .apiKey("sk-resp"),
        transport: jsonObjTransport,
      ),
      options: .init(structuredOutput: .jsonObject),
    )
    let jsonObjSession = LanguageModelSession(model: jsonObjModel)
    let jsonObjRes = try await jsonObjSession.respond(to: "Rate matcha", generating: ResponsesReview.self)
    #expect(jsonObjRes.content.title == "Matcha")
    #expect(jsonObjRes.content.rating == 5)
    #expect(jsonObjTransport.recordedRequests.count == 1)
    let jsonObjReq = try TestJSON.parse(try #require(jsonObjTransport.recordedRequests[0].body))
    #expect(jsonObjReq["text"]?["format"]?["type"] == .string("json_object"))
  }

  @Test("Vision controls native images and image data, including retained attachments")
  func encodesResponsesImageAttachments() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole)
    ])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .apiKey("sk-resp"), transport: transport),
    )
    #expect(model.capabilities.contains(.vision))
    let cgImage = try makeResponsesTestImage()
    let session = LanguageModelSession(model: model)
    let prompt = Prompt {
      "Inspect receipt."
      Attachment(cgImage).label("Front side")
    }
    try await session.respond(to: prompt)

    #expect(transport.recordedRequests.count == 1)
    let body = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let inputItems = try #require(body["input"]?.arrayValue)
    let contentParts = try #require(inputItems[0]["content"]?.arrayValue)
    #expect(contentParts.count == 3)
    #expect(contentParts[0] == .object(["type": .string("input_text"), "text": .string("Inspect receipt.")]))
    #expect(contentParts[1] == .object(["type": .string("input_text"), "text": .string("Front side")]))
    #expect(contentParts[2]["type"] == .string("input_image"))
    let imageURL = try #require(contentParts[2]["image_url"]?.stringValue)
    #expect(imageURL.hasPrefix("data:image/jpeg;base64,"))

    if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
      let textOnly = OpenAIResponsesModel(
        id: model.id, endpoint: model.endpoint, support: .init(capabilities: [], fileInputs: [.utf8Text]),
        options: .init(imageEncoding: .losslessPNG),
      )
      #expect(try await textOnly.supportsDataAttachmentType(.jpeg) == false)

      // Verify OS 27.2 Transcript.DataAttachment image passes through OpenAIResponsesModel
      let jpegBuffer = NSMutableData()
      let jpegDest = try #require(
        CGImageDestinationCreateWithData(jpegBuffer, UTType.jpeg.identifier as CFString, 1, nil)
      )
      CGImageDestinationAddImage(jpegDest, cgImage, nil)
      #expect(CGImageDestinationFinalize(jpegDest))
      let dataTranscript = Transcript(entries: [
        .prompt(
          .init(segments: [
            .text(.init(content: "Inspect data image")),
            .attachment(
              .init(content: .data(.init(contentType: .jpeg, content: jpegBuffer as Data)), label: "Scan")
            ),
          ]))
      ])
      do {
        try await LanguageModelSession(model: textOnly, transcript: dataTranscript).respond(to: "Go")
        Issue.record("Expected image data in history to be rejected")
      } catch LanguageModelError.unsupportedTranscriptContent {
        #expect(transport.recordedRequests.count == 1)
      }
      let dataTransport = StubHTTPTransport([
        try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole)
      ])
      let dataModel = OpenAIResponsesModel(
        id: "gpt-5.2",
        endpoint: .openAI(
          authentication: .apiKey("sk-resp"),
          transport: dataTransport,
        ),
      )
      #expect(try await dataModel.supportsDataAttachmentType(.jpeg))
      try await LanguageModelSession(model: dataModel, transcript: dataTranscript).respond(to: "Go")
      let dataBody = try TestJSON.parse(try #require(dataTransport.recordedRequests[0].body))
      let firstInputParts = try #require(dataBody["input"]?.arrayValue?.first?["content"]?.arrayValue)
      #expect(firstInputParts.contains(where: { $0["type"] == .string("input_image") }))
    }
  }

  @Test("An image returned by a tool cannot bypass the model's missing vision capability")
  func rejectsToolImageBeforeFollowUp() async throws {
    let transport = StubHTTPTransport([try .sseFixture(named: "openai-responses-reasoning-and-tools.sse")])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      support: .init(capabilities: [.reasoning, .toolCalling]),
    )
    let session = LanguageModelSession(model: model, tools: [StockChartTool()])
    do {
      try await session.respond(to: "Stock for A-42?")
      Issue.record("Expected the image in the tool result to be rejected")
    } catch LanguageModelError.unsupportedTranscriptContent(let details) {
      guard case .toolOutput = details.unsupportedContent.first else {
        Issue.record("Expected the rejected tool result")
        return
      }
    }
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Prunes orphaned tools and trailing dangling reasoning during stateless replay")
  func statelessToolPairingAndDanglingReasoning() async throws {
    let basicFixture = try Fixtures.loadData(named: "openai-responses-basic-stream.sse")

    // Reasoning left trailing after tool pairing must not be replayed.
    let orphanArgs = try GeneratedContent(json: #"{"sku":"ORPHAN"}"#)
    let pairedArgs = try GeneratedContent(json: #"{"sku":"PAIRED"}"#)
    let origin = "https://api.openai.com/v1/responses|responses|gpt-5.2"
    let danglingReasoning = Transcript.Reasoning(
      id: "r_dangling",
      metadata: [
        "rfm.origin": GeneratedContent(origin),
        "rfm.encrypted_content": GeneratedContent("enc_dangling"),
        "rfm.item_json": GeneratedContent(
          #"{"id":"rs_d","type":"reasoning","encrypted_content":"enc_dangling","summary":[]}"#),
      ],
      segments: [.text(.init(content: "Dangling thought"))],
      signature: Data("enc_dangling".utf8),
    )
    let transcript = Transcript(entries: [
      .prompt(.init(segments: [.text(.init(content: "First"))])),
      .toolCalls(
        .init([
          .init(id: "call_paired", toolName: "lookup_stock", arguments: pairedArgs),
          .init(id: "call_orphan", toolName: "lookup_stock", arguments: orphanArgs),
        ])),
      .toolOutput(.init(id: "call_paired", toolName: "lookup_stock", segments: [.text(.init(content: "12"))])),
      .toolOutput(.init(id: "out_orphan", toolName: "lookup_stock", segments: [.text(.init(content: "0"))])),
      .reasoning(danglingReasoning),
    ])
    let cleanTransport = StubHTTPTransport([.stream(chunks: [basicFixture])])
    let cleanModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(
        authentication: .apiKey("sk-resp"),
        transport: cleanTransport,
      ),
      options: .init(reasoningScope: .allTurns),
    )
    try await LanguageModelSession(model: cleanModel, transcript: transcript).respond(to: "Next")
    let cleanBody = try TestJSON.parse(try #require(cleanTransport.recordedRequests[0].body))
    #expect(cleanBody["store"] == .bool(false))
    let cleanInput = try #require(cleanBody["input"]?.arrayValue)
    let fcIDs = cleanInput.filter { $0["type"] == .string("function_call") }.compactMap { $0["call_id"]?.stringValue }
    let outIDs = cleanInput.filter { $0["type"] == .string("function_call_output") }.compactMap {
      $0["call_id"]?.stringValue
    }
    #expect(fcIDs == ["call_paired"])
    #expect(outIDs == ["call_paired"])
    #expect(!cleanInput.contains(where: { $0["type"] == .string("reasoning") }))
  }

  @Test("tokenUsageObserver reports exact usage even when structured validation throws ParsingError")
  func tokenUsageObserverReportsUsageOnParsingError() async throws {
    let invalidBody = """
      {
        "id": "resp_err_usage",
        "status": "completed",
        "output": [
          {
            "type": "message",
            "role": "assistant",
            "content": [{ "type": "output_text", "text": "{\\"title\\":\\"Cafe\\",\\"rating\\":99}" }]
          }
        ],
        "usage": {
          "input_tokens": 210,
          "output_tokens": 55,
          "input_tokens_details": { "cached_tokens": 80 },
          "output_tokens_details": { "reasoning_tokens": 19 }
        }
      }
      """
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let transport = StubHTTPTransport([.json(body: invalidBody)])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .apiKey("sk-resp"), transport: transport),
      tokenUsageObserver: { usage in
        observedUsage.withLock { $0.append(usage) }
      },
    )
    let session = LanguageModelSession(model: model)
    do {
      try await session.respond(to: "Parse", generating: ResponsesReview.self)
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch is GeneratedContent.ParsingError {
      // expected
    }
    let recorded = observedUsage.withLock { $0 }
    #expect(
      recorded == [RemoteTokenUsage(inputTokens: 210, outputTokens: 55, cachedInputTokens: 80, reasoningTokens: 19)])
  }

  @Test("Encrypted reasoning is scoped to the resolved path, not just the host", arguments: [true, false])
  func replaysOnlyForEquivalentPrefixes(samePath: Bool) async throws {
    let round2Answer = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_done","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"12 units."}]}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_2","status":"completed"}}

      data: [DONE]

      """
    let turn2Answer = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_t2","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Continued."}]}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_3","status":"completed"}}

      data: [DONE]

      """
    let transport1 = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-reasoning-and-tools.sse", chunking: .whole),
      .stream(chunks: [Data(round2Answer.utf8)]),
    ])
    let model1 = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(
        baseURL: #require(URL(string: samePath ? "https://api.openai.com/v1/" : "https://api.openai.com")),
        authentication: .apiKey("sk-resp"),
        transport: transport1,
      ),
      options: .init(reasoningScope: .allTurns),
    )
    let session1 = LanguageModelSession(model: model1, tools: [StockLookupTool()])
    try await session1.respond(to: "Stock for A-42?")

    let transport2 = StubHTTPTransport([.stream(chunks: [Data(turn2Answer.utf8)])])
    let model2 = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(
        authentication: .apiKey("sk-resp"),
        transport: transport2,
      ),
      options: .init(reasoningScope: .allTurns),
    )
    let session2 = LanguageModelSession(model: model2, tools: [StockLookupTool()], transcript: session1.transcript)
    let reply = try await session2.respond(to: "Check again")
    #expect(reply.content == "Continued.")

    let req2Body = try TestJSON.parse(try #require(transport2.recordedRequests[0].body))
    let req2Input = try #require(req2Body["input"]?.arrayValue)
    let replayedReasoning = req2Input.first { $0["type"] == .string("reasoning") }
    if samePath {
      #expect(replayedReasoning?["encrypted_content"] == .string("enc_blob_xyz"))
    } else {
      #expect(replayedReasoning == nil)
    }
  }

  @Test("Endpoint creation validates the base URL and executor creation validates the model ID")
  func exposesPublicEndpointURLAndValidatesConfiguration() throws {
    let bare = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: try #require(URL(string: "https://api.openai.com")), authentication: .none),
    )
    #expect(bare.endpointURL.absoluteString == "https://api.openai.com/responses")

    let v10 = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: try #require(URL(string: "https://api.example.com/v1.0")), authentication: .none),
    )
    #expect(v10.endpointURL.absoluteString == "https://api.example.com/v1.0/responses")

    let v123 = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(
        baseURL: #require(URL(string: "https://api.example.com/v1.2.3")), authentication: .none,
      ),
    )
    #expect(v123.endpointURL.absoluteString == "https://api.example.com/v1.2.3/responses")

    let malformedDot = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(
        baseURL: #require(URL(string: "https://api.example.com/v1..2")), authentication: .none,
      ),
    )
    #expect(malformedDot.endpointURL.absoluteString == "https://api.example.com/v1..2/responses")

    let azureExplicit = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(
        baseURL: try #require(
          URL(string: "https://my-resource.openai.azure.com/openai?api-version=2025-04-01-preview#frag")
        ),
        authentication: .none,
      ),
    )
    #expect(
      azureExplicit.endpointURL.absoluteString
        == "https://my-resource.openai.azure.com/openai/responses?api-version=2025-04-01-preview")

    // Invalid scheme rejected without leaking URL userinfo or query secrets into error diagnostics
    do {
      _ = try RemoteEndpoint.openAI(
        baseURL: #require(URL(string: "ftp://alice:top-secret@api.openai.com/v1?api_key=leak-me")),
        authentication: .none,
      )
      Issue.record("Expected incompatibleEndpoint for non-http(s) scheme")
    } catch let error as RemoteModelError {
      if case .incompatibleEndpoint(_, _, let message) = error {
        #expect(!message.contains("alice"))
        #expect(!message.contains("top-secret"))
        #expect(!message.contains("leak-me"))
        #expect(message.contains("ftp://api.openai.com/v1"))
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
      }
    }

    // Blank modelID rejected
    do {
      let blankModel = OpenAIResponsesModel(
        id: "   \n ",
        endpoint: .openAI(authentication: .none),
      )
      _ = try OpenAIResponsesModel.Executor(configuration: blankModel.executorConfiguration)
      Issue.record("Expected incompatibleEndpoint for blank modelID")
    } catch let error as RemoteModelError {
      if case .incompatibleEndpoint = error {
        // expected
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
      }
    }
  }

  @Test("Trims whitespace-only custom reasoningLevel and omits reasoning field from request body")
  func trimsCustomReasoningLevelWhitespace() async throws {
    let fixture = try Fixtures.loadData(named: "openai-responses-basic-stream.sse")
    let transport = StubHTTPTransport([
      .stream(chunks: [fixture]),
      .stream(chunks: [fixture]),
    ])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .apiKey("sk-resp"), transport: transport),
    )
    let session = LanguageModelSession(model: model)
    try await session.respond(to: "Blank effort", contextOptions: ContextOptions(reasoningLevel: .custom("  \t ")))
    try await session.respond(
      to: "Trimmed effort",
      contextOptions: ContextOptions(reasoningLevel: .custom("  xhigh  ")),
    )

    let req1 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(req1["reasoning"] == nil)
    #expect(req2["reasoning"]?["effort"] == .string("xhigh"))
  }

  @Test("Strips URL userinfo credentials before persisting rfm.origin into transcript metadata")
  func stripsUserinfoFromCanonicalOriginMetadata() async throws {
    let fixture = try Fixtures.loadData(named: "openai-responses-basic-stream.sse")
    let transport = StubHTTPTransport([.stream(chunks: [fixture])])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://alice:super-secret@proxy.example.com/v1")),
        authentication: .none,
        transport: transport,
      ),
    )
    let session = LanguageModelSession(model: model)
    try await session.respond(to: "Hello")

    let originValues = session.transcript.compactMap { entry -> String? in
      guard case .response(let resp) = entry else { return nil }
      return try? resp.metadata["rfm.origin"]?.value(String.self)
    }
    #expect(originValues == ["https://proxy.example.com/v1/responses|responses|gpt-5.2"])
    #expect(originValues.allSatisfy { !$0.contains("alice") && !$0.contains("super-secret") })
  }

  @Test("Encodes declared PDFs as Responses input_file with or without vision")
  func supportsPDFAttachments() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
      return
    }

    let baseURL = RemoteEndpoint.openAIBaseURL
    let pdfBytes = Data("%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF".utf8)
    let pdfBytesB = Data("%PDF-1.4\nsecond-doc".utf8)
    let basicFixture = try Fixtures.loadData(named: "openai-responses-basic-stream.sse")

    let transport = StubHTTPTransport([
      .stream(chunks: [basicFixture]),
      .stream(chunks: [basicFixture]),
      .stream(chunks: [basicFixture]),
    ])
    let pdfModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: transport),
    )
    #expect(try await pdfModel.supportsDataAttachmentType(.pdf) == true)

    let pdfOnlyModel = OpenAIResponsesModel(
      id: pdfModel.id, endpoint: pdfModel.endpoint,
      support: .init(capabilities: [], fileInputs: [.document(.pdf)]),
    )
    #expect(!pdfOnlyModel.capabilities.contains(.vision))
    #expect(try await pdfOnlyModel.supportsDataAttachmentType(.pdf) == true)
    #expect(try await pdfOnlyModel.supportsDataAttachmentType(.png) == false)

    let pdfOnlyPrompt = Prompt {
      Attachment(data: pdfBytes, contentType: .pdf)
    }
    try await LanguageModelSession(model: pdfOnlyModel).respond(to: pdfOnlyPrompt)

    let cgImage = try makeResponsesTestImage()
    let mixedPrompt = Prompt {
      "Compare the PDF and scan."
      Attachment(data: pdfBytes, contentType: .pdf).label("Invoice PDF")
      Attachment(cgImage).label("Receipt scan")
      Attachment(data: pdfBytesB, contentType: .pdf)
    }
    try await LanguageModelSession(model: pdfModel).respond(to: mixedPrompt)
    try await LanguageModelSession(model: pdfModel).respond(to: "Plain text only")

    #expect(transport.recordedRequests.count == 3)

    let pdfOnlyBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let pdfOnlyParts = try #require(pdfOnlyBody["input"]?[0]?["content"]?.arrayValue)
    #expect(pdfOnlyParts.count == 1)
    #expect(pdfOnlyParts[0]["type"] == .string("input_file"))
    #expect(pdfOnlyParts[0]["filename"] == .string("document.pdf"))
    let fileData = try #require(pdfOnlyParts[0]["file_data"]?.stringValue)
    #expect(fileData.hasPrefix("data:application/pdf;base64,"))
    let decodedPDF = try #require(
      Data(base64Encoded: String(fileData.dropFirst("data:application/pdf;base64,".count))))
    #expect(decodedPDF == pdfBytes)

    let mixedBody = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let mixedParts = try #require(mixedBody["input"]?[0]?["content"]?.arrayValue)
    #expect(mixedParts.count == 6)
    #expect(mixedParts[0] == .object(["type": .string("input_text"), "text": .string("Compare the PDF and scan.")]))
    #expect(mixedParts[1] == .object(["type": .string("input_text"), "text": .string("Invoice PDF")]))
    #expect(mixedParts[2]["type"] == .string("input_file"))
    #expect(mixedParts[3] == .object(["type": .string("input_text"), "text": .string("Receipt scan")]))
    #expect(mixedParts[4]["type"] == .string("input_image"))
    #expect(mixedParts[5]["type"] == .string("input_file"))

    let plainBody = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    let plainParts = try #require(plainBody["input"]?[0]?["content"]?.arrayValue)
    #expect(plainParts.count == 1)
    #expect(plainParts[0] == .object(["type": .string("input_text"), "text": .string("Plain text only")]))
  }

  @Test("Stateless Responses preserves call_id without inventing missing item IDs on gateway routes")
  func verifiesThirdPartyResponsesGatewaysOffline() async throws {
    let toolCallSSE = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"call_gw_1","name":"lookup_stock","arguments":"{\\"sku\\":\\"GW-9\\"}"}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_gw_1","status":"completed","usage":{"input_tokens":12,"output_tokens":6,"total_tokens":18}}}

      data: [DONE]

      """
    let finalAnswerSSE = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"12 units ready."}]}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_gw_2","status":"completed","usage":{"input_tokens":24,"output_tokens":5,"total_tokens":29}}}

      data: [DONE]

      """

    struct GatewaySpec {
      let baseURL: String
      let expectedEndpoint: String
      let modelID: String
      let authentication: RemoteAuthentication
      let expectedAuthHeader: String?
    }

    let gateways: [GatewaySpec] = [
      GatewaySpec(
        baseURL: "https://openrouter.ai/api/v1",
        expectedEndpoint: "https://openrouter.ai/api/v1/responses",
        modelID: "openai/gpt-5-mini",
        authentication: .apiKey("sk-or-gateway-test"),
        expectedAuthHeader: "Bearer sk-or-gateway-test",
      ),
      GatewaySpec(
        baseURL: "http://localhost:11434/v1",
        expectedEndpoint: "http://localhost:11434/v1/responses",
        modelID: "qwen3:8b",
        authentication: .none,
        expectedAuthHeader: nil,
      ),
      GatewaySpec(
        baseURL: "http://localhost:8000/v1",
        expectedEndpoint: "http://localhost:8000/v1/responses",
        modelID: "Qwen/Qwen3-8B",
        authentication: .none,
        expectedAuthHeader: nil,
      ),
    ]

    for gateway in gateways {
      let transport = StubHTTPTransport([
        .stream(chunks: [Data(toolCallSSE.utf8)]),
        .stream(chunks: [Data(finalAnswerSSE.utf8)]),
      ])
      let model = OpenAIResponsesModel(
        id: gateway.modelID,
        endpoint: try .openAI(
          baseURL: try #require(URL(string: gateway.baseURL)),
          authentication: gateway.authentication,
          transport: transport,
        ),
        options: .init(execution: .init(retryPolicy: .disabled)),
      )
      #expect(model.endpointURL.absoluteString == gateway.expectedEndpoint)

      let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
      let reply = try await session.respond(to: "Check stock for GW-9")
      #expect(reply.content == "12 units ready.")

      // 2 requests: tool call turn -> tool output round-trip (zero probing retries)
      #expect(transport.recordedRequests.count == 2)
      for request in transport.recordedRequests {
        #expect(request.url.absoluteString == gateway.expectedEndpoint)
        #expect(request.headers["Authorization"] == gateway.expectedAuthHeader)
        #expect(request.sensitiveHeaderNames.contains("authorization") == (gateway.expectedAuthHeader != nil))
        let body = try TestJSON.parse(try #require(request.body))
        #expect(body["store"] == .bool(false))
        #expect(body["include"] == nil)
        #expect(body["previous_response_id"] == nil)
        #expect(body["conversation"] == nil)
      }

      let req2Body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
      let req2Input = try #require(req2Body["input"]?.arrayValue)
      let callItems = req2Input.filter { $0["type"] == .string("function_call") }
      let outputItems = req2Input.filter { $0["type"] == .string("function_call_output") }
      #expect(callItems.count == 1)
      #expect(callItems[0]["id"] == nil)
      #expect(callItems[0]["call_id"] == .string("call_gw_1"))
      #expect(outputItems.count == 1)
      #expect(outputItems[0]["call_id"] == .string("call_gw_1"))
      #expect(outputItems[0]["output"]?.stringValue?.contains("GW-9") == true)
    }

    // Confirm HTTP 400 on `store: false` propagates immediately in 1 request.
    let rejectStoreTransport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: 'store'"}}"#)
    ])
    let strictPrivacyModel = OpenAIResponsesModel(
      id: "Qwen/Qwen3-8B",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "http://localhost:8000/v1")),
        authentication: .none,
        transport: rejectStoreTransport,
      ),
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    do {
      try await LanguageModelSession(model: strictPrivacyModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.httpError when gateway rejects store: false")
    } catch let error as RemoteModelError {
      if case .httpError(let statusCode, _, _, _) = error {
        #expect(statusCode == 400)
      } else {
        Issue.record("Expected httpError(400), got \(error)")
      }
    }
    #expect(rejectStoreTransport.recordedRequests.count == 1)
    let rejectedBody = try TestJSON.parse(try #require(rejectStoreTransport.recordedRequests[0].body))
    #expect(rejectedBody["store"] == .bool(false))
  }

  @Test("OpenAI Responses embedded SSE errors honor 2xx Retry-After and x-should-retry headers")
  func embeddedSSEErrorsHonorResponseHeaders() async throws {
    let rateLimitedSSE =
      "event: response.failed\n"
      + #"data: {"type":"response.failed","response":{"id":"resp_rl","status":"failed","error":{"code":"rate_limit_exceeded","message":"Slow down"}}}"#
      + "\n\n"
    let overloadedSSE =
      "event: response.failed\n"
      + #"data: {"type":"response.failed","response":{"id":"resp_ov","status":"failed","error":{"code":"overloaded","message":"Busy"}}}"#
      + "\n\n"

    // 1. Retry-After > longestServerWait fails fast with resetDate populated and zero retries.
    let rateTransport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "Retry-After": "120"]),
        chunks: [Data(rateLimitedSSE.utf8)],
      )
    ])
    let rateModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(
        authentication: .apiKey("sk-resp"),
        transport: rateTransport,
      ),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2, longestServerWait: .seconds(5)))),
    )
    do {
      try await LanguageModelSession(model: rateModel).respond(to: "Go")
      Issue.record("Expected LanguageModelError.rateLimited")
    } catch LanguageModelError.rateLimited(let details) {
      #expect(details.resetDate != nil)
    }
    #expect(rateTransport.recordedRequests.count == 1)

    // 2. x-should-retry: false on HTTP 200 suppresses retries even when the SSE stream stalls after the error event.
    let stalledController = StubHTTPStreamController()
    stalledController.yield(overloadedSSE)
    let noRetryTransport = StubHTTPTransport([
      .controlledStream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-should-retry": "false"]),
        controller: stalledController,
      ),
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole),
    ])
    let noRetryModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(
        authentication: .apiKey("sk-resp"),
        transport: noRetryTransport,
      ),
      options: .init(execution: .init(sseIdleTimeout: .milliseconds(50), retryPolicy: .init(maxRetries: 2))),
    )
    do {
      try await LanguageModelSession(model: noRetryModel).respond(to: "Go")
      Issue.record("Expected RemoteModelError.serverError without retry")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
      }
    }
    #expect(stalledController.isCancelled == true)
    #expect(noRetryTransport.recordedRequests.count == 1)

    // 3. Embedded error followed by a trailing transport drop propagates the embedded error (honoring Retry-After)
    //    instead of retrying the subsequent network error.
    let droppedTransport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "Retry-After": "120"]),
        chunks: [Data(rateLimitedSSE.utf8)],
        trailingError: URLError(.networkConnectionLost),
      ),
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole),
    ])
    let droppedModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(
        authentication: .apiKey("sk-resp"),
        transport: droppedTransport,
      ),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2, longestServerWait: .seconds(5)))),
    )
    do {
      try await LanguageModelSession(model: droppedModel).respond(to: "Go")
      Issue.record("Expected LanguageModelError.rateLimited before trailing transport error")
    } catch LanguageModelError.rateLimited(let details) {
      #expect(details.resetDate != nil)
    }
    #expect(droppedTransport.recordedRequests.count == 1)
  }

  @Test(
    "Responses cancellation takes precedence over failure and failure over completion",
    arguments: ["unary", "response.completed", "response.failed", "error"],
  )
  func conflictingResponseStatuses(_ event: String) async throws {
    for (outer, inner, cancelled) in [
      ("failed", "completed", false), ("completed", "error", false),
      ("failed", "cancelled", true), ("canceled", "failed", true), ("cancelled", "completed", true),
    ] {
      let payload =
        #"{"status":"\#(outer)","error":null,"code":503,"message":"Busy","output_text":"ignore","usage":{"input_tokens":20},"response":{"status":"\#(inner)","error":null,"output_text":"ignore","usage":{"input_tokens":20}}}"#
      let reply: StubHTTPResponse =
        event == "unary" ? .json(body: payload) : .stream(chunks: [Data("event: \(event)\ndata: \(payload)\n\n".utf8)])
      let transport = StubHTTPTransport([reply])
      let usage = Mutex<[RemoteTokenUsage]>([])
      let model = OpenAIResponsesModel(
        id: "test",
        endpoint: .openAI(authentication: .none, transport: transport),
        options: .init(execution: .init(retryPolicy: .disabled)),
        tokenUsageObserver: { value in usage.withLock { $0.append(value) } },
      )
      do {
        try await LanguageModelSession(model: model).respond(to: "Hi")
        Issue.record("Expected rejection of outer \(outer), nested \(inner)")
      } catch is CancellationError {
        #expect(cancelled)
      } catch let error as RemoteModelError {
        #expect(!cancelled)
        #expect(error.statusCode == 503)
      }
      #expect(usage.withLock { $0.isEmpty })
    }
  }

  @Test("An unrecognized Responses status does not hide a flat error with null output")
  func unavailableResponseWithNullOutput() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"status":"UNAVAILABLE","code":503,"message":"Busy","output":null}"#)
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    do {
      try await LanguageModelSession(model: model).respond(to: "Hi")
      Issue.record("Expected the provider's HTTP 503 error")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == 503)
    }
  }

  @Test("Unary HTTP 200 JSON embedded errors honor retry limits and suppression in Responses")
  func unaryJSONEmbeddedErrorsHonorRetryLimitsAndSuppression() async throws {
    let baseURL = RemoteEndpoint.openAIBaseURL
    let okJSON =
      #"{"id":"resp_ok","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"OK"}]}]}"#
    let overloadedJSON = #"{"id":"resp_ov","status":"failed","error":{"code":"overloaded","message":"Busy"}}"#
    let rateLimitedJSON =
      #"{"id":"resp_rl","status":"failed","error":{"code":"rate_limit_exceeded","message":"Slow down"}}"#
    let invalidRequestJSON =
      #"{"id":"resp_inv","status":"failed","error":{"code":"invalid_request","message":"Bad input"}}"#

    // 1. x-should-retry: false suppresses retries on a retryable embedded error.
    let noRetryTransport = StubHTTPTransport([
      .json(statusCode: 200, headers: ["x-should-retry": "false"], body: overloadedJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let noRetryModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: noRetryTransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2))),
    )
    do {
      try await LanguageModelSession(model: noRetryModel).respond(to: "Go")
      Issue.record("Expected RemoteModelError.serverError without retry")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
      }
    }
    #expect(noRetryTransport.recordedRequests.count == 1)

    // 2. Retry-After exceeding longestServerWait fails fast with zero retries.
    let retryAfterTransport = StubHTTPTransport([
      .json(statusCode: 200, headers: ["Retry-After": "120"], body: rateLimitedJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let retryAfterModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: retryAfterTransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2, longestServerWait: .seconds(5)))),
    )
    do {
      try await LanguageModelSession(model: retryAfterModel).respond(to: "Go")
      Issue.record("Expected LanguageModelError.rateLimited without retry")
    } catch LanguageModelError.rateLimited(let details) {
      #expect(details.resetDate != nil)
    }
    #expect(retryAfterTransport.recordedRequests.count == 1)

    // 3. HTTP 200 x-should-retry: true does NOT force retry on a non-retryable embedded error.
    let guardTransport = StubHTTPTransport([
      .json(statusCode: 200, headers: ["x-should-retry": "true"], body: invalidRequestJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let guardModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: guardTransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2))),
    )
    do {
      try await LanguageModelSession(model: guardModel).respond(to: "Go")
      Issue.record("Expected RemoteModelError.streamInterrupted without retry")
    } catch let error as RemoteModelError {
      if case .streamInterrupted(let message) = error {
        #expect(message.contains("[invalid_request]"))
      } else {
        Issue.record("Expected streamInterrupted, got \(error)")
      }
    }
    #expect(guardTransport.recordedRequests.count == 1)

    // 4. Retryable embedded error stops once maxRetries is exhausted (1 initial + 1 retry = 2 requests).
    let maxRetriesTransport = StubHTTPTransport([
      .json(statusCode: 200, body: overloadedJSON),
      .json(statusCode: 200, body: overloadedJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let maxRetriesModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: maxRetriesTransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 1))),
    )
    do {
      try await LanguageModelSession(model: maxRetriesModel).respond(to: "Go")
      Issue.record("Expected RemoteModelError.serverError after exhausting maxRetries")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
      }
    }
    #expect(maxRetriesTransport.recordedRequests.count == 2)

    // 5. Statusless bare `{"error": ...}` and flat `{"detail": ...}` HTTP 200 JSON envelopes,
    //    bare `data: {"error": ...}` SSE frames, and non-JSON `event: error` frames are never silently accepted.
    let bareErrorTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["x-should-retry": "false"],
        body: #"{"error":{"code":"overloaded","message":"Bare envelope"}}"#,
      ),
      .json(statusCode: 200, body: okJSON),
    ])
    let bareErrorModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: bareErrorTransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2))),
    )
    do {
      try await LanguageModelSession(model: bareErrorModel).respond(to: "Go")
      Issue.record("Expected RemoteModelError.serverError for bare HTTP 200 error envelope")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, let msg) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
        #expect(msg == "Bare envelope")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
      }
    }
    #expect(bareErrorTransport.recordedRequests.count == 1)

    let flatDetailTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["Retry-After": "120"],
        body: #"{"code":"rate_limit_exceeded","detail":"Gateway throttled"}"#,
      )
    ])
    let flatDetailModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: flatDetailTransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2, longestServerWait: .seconds(5)))),
    )
    do {
      try await LanguageModelSession(model: flatDetailModel).respond(to: "Go")
      Issue.record("Expected LanguageModelError.rateLimited for flat detail envelope")
    } catch LanguageModelError.rateLimited(let details) {
      #expect(details.resetDate != nil)
    }
    #expect(flatDetailTransport.recordedRequests.count == 1)

    let bareSSEController = StubHTTPStreamController()
    bareSSEController.yield(#"data: {"error":{"code":"overloaded","message":"Untyped SSE error"}}"# + "\n\n")
    let bareSSETransport = StubHTTPTransport([
      .controlledStream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-should-retry": "false"]),
        controller: bareSSEController,
      ),
      .json(statusCode: 200, body: okJSON),
    ])
    let bareSSEModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: bareSSETransport),
      options: .init(execution: .init(sseIdleTimeout: .milliseconds(50), retryPolicy: .init(maxRetries: 2))),
    )
    do {
      try await LanguageModelSession(model: bareSSEModel).respond(to: "Go")
      Issue.record("Expected RemoteModelError.serverError for untyped SSE error frame")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
      }
    }
    #expect(bareSSEController.isCancelled == true)
    #expect(bareSSETransport.recordedRequests.count == 1)

    let plainTextSSETransport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data("event: error\ndata: Upstream gateway fault\n\n".utf8)],
      )
    ])
    let plainTextSSEModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: plainTextSSETransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2))),
    )
    do {
      try await LanguageModelSession(model: plainTextSSEModel).respond(to: "Go")
      Issue.record("Expected RemoteModelError.streamInterrupted for plain-text error SSE")
    } catch let error as RemoteModelError {
      if case .streamInterrupted(let message) = error {
        #expect(message.contains("Upstream gateway fault"))
      } else {
        Issue.record("Expected streamInterrupted, got \(error)")
      }
    }
    #expect(plainTextSSETransport.recordedRequests.count == 1)

    // Explicit `"error": null` on a valid completed Responses payload is still accepted normally.
    let nullErrorOK =
      #"{"id":"resp_null_err","status":"completed","error":null,"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Valid OK"}]}]}"#
    let nullErrorTransport = StubHTTPTransport([.json(statusCode: 200, body: nullErrorOK)])
    let nullErrorModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: nullErrorTransport),
    )
    let validReply = try await LanguageModelSession(model: nullErrorModel).respond(to: "Go")
    #expect(validReply.content == "Valid OK")

    // 6. Cancelled SSE and unary Responses payloads carrying a transient error NEVER retry and throw CancellationError.
    let cancelledSSE =
      "event: response.cancelled\n"
      + #"data: {"type":"response.cancelled","response":{"id":"resp_c","status":"cancelled","error":{"code":"overloaded","message":"Cancelled during overload"}}}"#
      + "\n\n"
    let cancelledSSETransport = StubHTTPTransport([
      .stream(chunks: [Data(cancelledSSE.utf8)]),
      .json(statusCode: 200, body: okJSON),
    ])
    let cancelledSSEModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: cancelledSSETransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2))),
    )
    await #expect(throws: CancellationError.self) {
      try await LanguageModelSession(model: cancelledSSEModel).respond(to: "Go")
    }
    #expect(cancelledSSETransport.recordedRequests.count == 1)

    let cancelledUnaryTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        body: #"{"id":"resp_cu","status":"cancelled","error":{"code":"overloaded","message":"Cancelled"}}"#,
      ),
      .json(statusCode: 200, body: okJSON),
    ])
    let cancelledUnaryModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: cancelledUnaryTransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2))),
    )
    await #expect(throws: CancellationError.self) {
      try await LanguageModelSession(model: cancelledUnaryModel).respond(to: "Go")
    }
    #expect(cancelledUnaryTransport.recordedRequests.count == 1)

    // 7. Message-less `{"type":"error","code":"overloaded"}` and `{"status":"error","code":"overloaded"}` are rejected.
    let minimalErrorTransport = StubHTTPTransport([
      .json(statusCode: 200, headers: ["x-should-retry": "false"], body: #"{"type":"error","code":"overloaded"}"#),
      .json(statusCode: 200, headers: ["x-should-retry": "false"], body: #"{"status":"error","code":"overloaded"}"#),
    ])
    let minimalErrorModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(baseURL: baseURL, authentication: .apiKey("sk-resp"), transport: minimalErrorTransport),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2))),
    )
    for _ in 0..<2 {
      do {
        try await LanguageModelSession(model: minimalErrorModel).respond(to: "Go")
        Issue.record("Expected serverError(503) for minimal HTTP 200 error envelope")
      } catch let error as RemoteModelError {
        if case .serverError(let statusCode, let providerCode, _, _) = error {
          #expect(statusCode == 503)
          #expect(providerCode == "overloaded")
        } else {
          Issue.record("Expected serverError(503), got \(error)")
        }
      }
    }
    #expect(minimalErrorTransport.recordedRequests.count == 2)
  }

  @Test("Responses drops unencrypted reasoning during stateless replay")
  func responsesDropsUnencryptedAndDanglingReasoning() async throws {
    let unencryptedReasoningSSE = """
      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":0,"item":{"id":"rs_no_enc","type":"reasoning","summary":[]}}

      event: response.reasoning_summary_text.delta
      data: {"type":"response.reasoning_summary_text.delta","output_index":0,"item_id":"rs_no_enc","delta":"Summary without encrypted content"}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_no_enc","type":"reasoning","summary":[{"type":"summary_text","text":"Summary without encrypted content"}]}}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":1,"item":{"id":"fc_u1","type":"function_call","call_id":"call_u1","name":"lookup_stock","arguments":"{\\"sku\\":\\"PLUTO-1\\"}"}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_u1","status":"completed"}}

      data: [DONE]

      """
    let finalSSE = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_u2","type":"message","role":"assistant","content":[{"type":"output_text","text":"Pluto in stock."}]}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_u2","status":"completed"}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(unencryptedReasoningSSE.utf8)]),
      .stream(chunks: [Data(finalSSE.utf8)]),
    ])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .apiKey("sk-test"), transport: transport),
    )
    let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
    let reply = try await session.respond(to: "Check PLUTO-1")
    #expect(reply.content == "Pluto in stock.")

    // Request 2 MUST NOT replay `rs_no_enc` because it lacks `encrypted_content` under `store: false`!
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let req2Input = try #require(req2["input"]?.arrayValue)
    #expect(!req2Input.contains(where: { $0["type"] == .string("reasoning") }))
  }
}
