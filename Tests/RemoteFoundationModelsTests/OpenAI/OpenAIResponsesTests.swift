import CoreGraphics
import Foundation
import FoundationModels
import Synchronization
import Testing
import UniformTypeIdentifiers
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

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
  @Test(
    "Stateless Responses gateway examples preserve paths, auth and tool links across an optional-field rejection",
    arguments: ["https://openrouter.ai/api/v1", "http://localhost:11434/v1", "http://localhost:8000/v1"],
  )
  func gatewayExamples(base: String) async throws {
    let authenticated = base.hasPrefix("https:")
    let transport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: include reasoning.encrypted_content"}}"#),
      .json(
        body: """
          {"status":"completed","output":[{"type":"function_call","call_id":"lookup-1",
          "name":"lookup_stock","arguments":"{\\"sku\\":\\"abc\\"}"}]}
          """),
      .stream(chunks: [
        Data(
          """
          event: response.output_text.delta
          data: {"type":"response.output_text.delta","output_index":0,"delta":"12"}

          event: response.completed
          data: {"type":"response.completed","response":{"status":"completed","error":null}}


          """.utf8)
      ]),
    ])
    let model = OpenAIResponsesModel(
      baseURL: URL(string: base)!, modelID: "test",
      authentication: authenticated ? .apiKey("gateway") : .none,
      options: .init(compatibilityPolicy: .adaptive), transport: transport,
    )
    let response = try await LanguageModelSession(model: model, tools: [StockLookupTool()]).respond(to: "Check abc")
    #expect(response.content == "12")
    let requests = transport.recordedRequests
    try #require(requests.count == 3)
    for (index, request) in requests.enumerated() {
      #expect(request.url.absoluteString == base + "/responses")
      #expect(request.headers["Authorization"] == (authenticated ? "Bearer gateway" : nil))
      let body = try JSONObject.parse(#require(request.body))
      #expect(body["store"] == false && body["previous_response_id"] == nil && body["conversation"] == nil)
      #expect(body["include"] == (index == 0 ? .array(["reasoning.encrypted_content"]) : nil))
    }
    let last = try JSONObject.parse(#require(requests.last?.body))
    let items = try #require(last["input"]?.arrayValue)
    #expect(
      items.filter { $0["call_id"] == "lookup-1" }.compactMap { $0["type"]?.stringValue }
        == ["function_call", "function_call_output"])
  }

  @Test("Adaptive Responses never removes store:false to satisfy an incompatible gateway")
  func rejectsStatefulOnlyGateway() async throws {
    let transport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: store"}}"#)
    ])
    let model = OpenAIResponsesModel(
      baseURL: URL(string: "http://localhost:8000/v1")!, modelID: "test",
      authentication: .none, options: .init(compatibilityPolicy: .adaptive), transport: transport,
    )
    await #expect(throws: RemoteModelError.self) { _ = try await LanguageModelSession(model: model).respond(to: "hi") }
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Executor.Configuration is pure-value Hashable & Sendable with stateless notStored default")
  func configurationIsKeylessAndStatelessByDefault() throws {
    let baseURL = try #require(URL(string: "https://api.openai.com/v1"))
    let a = OpenAIResponsesModel.Executor.Configuration(baseURL: baseURL, modelID: "gpt-5.2")
    let b = OpenAIResponsesModel.Executor.Configuration(baseURL: baseURL, modelID: "gpt-5.2", options: .default)
    #expect(a == b)
    #expect(a.hashValue == b.hashValue)
    #expect(a.options.storagePolicy == .notStored)
    #expect(a.options.includesEncryptedReasoning == true)
    #expect(a.options.compatibilityPolicy == .strict)
    #expect(a.options.replaysPriorTurnReasoning == false)
    #expect(a.options.allowsJSONObjectFallback == false)
  }

  @Test("Streams Responses with store: false, include encrypted_content, zero server-state IDs, and sanitized observer")
  func streamsStatelessResponsesWithSanitizedObserver() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .splitUTF8AndCRLF)
    ])
    let observed = Mutex<[OutboundRequestSnapshot]>([])
    let model = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp-secret"),
      transport: transport,
      outboundRequestObserver: { snap in
        observed.withLock { $0.append(snap) }
      },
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

    let req = try #require(transport.recordedRequests.first)
    #expect(req.url.absoluteString == "https://api.openai.com/v1/responses")
    #expect(req.headers["Authorization"] == "Bearer sk-resp-secret")

    let snapshots = observed.withLock { $0 }
    #expect(snapshots.count == 1)
    #expect(snapshots[0].headers["Authorization"] == nil)

    let body = try JSONObject.parse(try #require(req.body))
    #expect(body["store"] == .bool(false))
    #expect(body["previous_response_id"] == nil)
    #expect(body["conversation"] == nil)
    #expect(body["include"] == .array([.string("reasoning.encrypted_content")]))
    #expect(body["instructions"] == .string("Answer concisely."))
    #expect(body["stream"] == .bool(true))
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
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: .disabled),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    do {
      _ = try await session.respond(to: "Go")
      Issue.record("Expected RemoteModelError.streamInterrupted")
    } catch let error as RemoteModelError {
      if case .streamInterrupted = error {
        // expected
      } else {
        Issue.record("Expected streamInterrupted, got \(error)")
      }
    }
  }

  @Test(
    "Replays encrypted reasoning + function_call in order inside current turn, prunes prior turns, drops unencrypted/dangling reasoning, and isolates canonicalOrigin"
  )
  func orderedEncryptedReasoningReplayPruningAndOriginIsolation() async throws {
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
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      options: .init(storagePolicy: .notStored, replaysPriorTurnReasoning: false),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
    let turn1 = try await session.respond(to: "Stock for A-42?")
    #expect(turn1.content == "12 units in stock.")

    let turn2 = try await session.respond(to: "Thanks!")
    #expect(turn2.content == "You are welcome.")

    // Request 2 (active tool loop): MUST replay encrypted reasoning BEFORE function_call, then function_call_output
    let req2Body = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    let req2Input = try #require(req2Body["input"]?.arrayValue)
    let req2Types = req2Input.compactMap { $0["type"]?.stringValue }
    #expect(req2Types == ["message", "reasoning", "function_call", "function_call_output"])
    #expect(req2Input[1]["encrypted_content"] == .string("enc_blob_xyz"))
    #expect(req2Input[2]["call_id"] == .string("call_resp_1"))

    // Request 3 (Turn 2 after new prompt): prior-turn reasoning MUST be pruned
    let req3Body = try JSONObject.parse(try #require(transport.recordedRequests[2].body))
    let req3Input = try #require(req3Body["input"]?.arrayValue)
    #expect(!req3Input.contains(where: { $0["type"] == .string("reasoning") }))

    // Cross-origin switch (different modelID) with `replaysPriorTurnReasoning: true`:
    // MUST NOT replay foreign `reasoning` item with `enc_blob_xyz`!
    let foreignTransport = StubHTTPTransport([.stream(chunks: [Data(turn2Answer.utf8)])])
    let foreignModel = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.3",
      authentication: .apiKey("sk-resp"),
      options: .init(storagePolicy: .notStored, replaysPriorTurnReasoning: true),
      transport: foreignTransport,
    )
    let foreignSession = LanguageModelSession(
      model: foreignModel,
      tools: [StockLookupTool()],
      transcript: session.transcript,
    )
    _ = try await foreignSession.respond(to: "Check again")
    let foreignBody = try JSONObject.parse(try #require(foreignTransport.recordedRequests[0].body))
    let foreignInput = try #require(foreignBody["input"]?.arrayValue)
    #expect(!foreignInput.contains(where: { $0["type"] == .string("reasoning") }))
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
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    let structured = try await session.respond(to: "Review espresso", generating: ResponsesReview.self)
    #expect(structured.content.title == "Espresso")
    #expect(structured.content.rating == 5)

    // Verify Request 1 sent `text.format.type == "json_schema"` with `strict: true`
    let req1 = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    #expect(req1["text"]?["format"]?["type"] == .string("json_schema"))
    #expect(req1["text"]?["format"]?["strict"] == .bool(true))

    // Verify Turn 2 replays the held commentary message before the final assistant message on same origin
    _ = try await session.respond(to: "Tell me more")
    let req2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    let req2Input = try #require(req2["input"]?.arrayValue)
    let commentaryItems = req2Input.filter { $0["phase"] == .string("commentary") }
    #expect(commentaryItems.count == 1)
  }

  @Test(
    "Tier 1 -> Tier 2 portableSchema, client GuideViolations, opt-in Tier 3 json_object, and explicit strict: false on non-strict tools"
  )
  func structuredTiersAndExplicitNonStrictTools() async throws {
    let validStructuredSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg_1","delta":"{\\"title\\":\\"Latte\\",\\"rating\\":4}"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_ok","status":"completed","usage":{"input_tokens":10,"output_tokens":8,"total_tokens":18}}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Invalid schema: minimum is not supported"}}"#),
      .stream(chunks: [Data(validStructuredSSE.utf8)]),
    ])
    let model = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      options: .init(
        initialCapabilities: OpenAICompatibilityCapabilities(toolCalling: .nativeNonStrict)
      ),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [StockLookupTool()])
    let result = try await session.respond(to: "Rate latte", generating: ResponsesReview.self)
    #expect(result.content.title == "Latte")
    #expect(result.content.rating == 4)
    #expect(transport.recordedRequests.count == 2)

    // Verify explicit `strict: false` on non-strict Responses tool definition
    let req1 = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let req1Tools = try #require(req1["tools"]?.arrayValue)
    #expect(req1Tools[0]["strict"] == .bool(false))
    #expect(req1["text"]?["format"]?["schema"]?["properties"]?["rating"]?["minimum"] != nil)

    let req2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    #expect(req2["text"]?["format"]?["schema"]?["properties"]?["rating"]?["minimum"] == nil)

    // Opt-in Tier 3 json_object with fence stripping
    let fencedSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg_f","delta":"```json\\n{\\"title\\":\\"Matcha\\",\\"rating\\":5}\\n```"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_t3","status":"completed","usage":{"input_tokens":10,"output_tokens":10,"total_tokens":20}}}

      data: [DONE]

      """
    let t3Transport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"text.format json_schema is not supported"}}"#),
      .stream(chunks: [Data(fencedSSE.utf8)]),
    ])
    let t3Model = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      modelID: "proxy-model",
      authentication: .apiKey("sk-resp"),
      options: .init(allowsJSONObjectFallback: true),
      transport: t3Transport,
    )
    let t3Session = LanguageModelSession(model: t3Model)
    let t3Res = try await t3Session.respond(to: "Rate matcha", generating: ResponsesReview.self)
    #expect(t3Res.content.title == "Matcha")
    #expect(t3Res.content.rating == 5)
    let t3Req2 = try JSONObject.parse(try #require(t3Transport.recordedRequests[1].body))
    #expect(t3Req2["text"]?["format"]?["type"] == .string("json_object"))
  }

  @Test("Encodes native image attachments into Responses input_image data URIs and supports OS 27.2 data attachments")
  func encodesResponsesImageAttachments() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole)
    ])
    let observed = Mutex<[OutboundRequestSnapshot]>([])
    let model = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      transport: transport,
      outboundRequestObserver: { snap in
        observed.withLock { $0.append(snap) }
      },
    )
    let cgImage = try makeResponsesTestImage()
    let session = LanguageModelSession(model: model)
    let prompt = Prompt {
      "Inspect receipt."
      Attachment(cgImage).label("Front side")
    }
    _ = try await session.respond(to: prompt)

    #expect(observed.withLock { $0.first?.hasImageAttachments } == true)
    let body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let inputItems = try #require(body["input"]?.arrayValue)
    let contentParts = try #require(inputItems[0]["content"]?.arrayValue)
    #expect(contentParts.count == 3)
    #expect(contentParts[0] == .object(["type": .string("input_text"), "text": .string("Inspect receipt.")]))
    #expect(contentParts[1] == .object(["type": .string("input_text"), "text": .string("Front side")]))
    #expect(contentParts[2]["type"] == .string("input_image"))
    let imageURL = try #require(contentParts[2]["image_url"]?.stringValue)
    #expect(imageURL.hasPrefix("data:image/jpeg;base64,"))

    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        #expect(try await model.supportsDataAttachmentType(.png) == true)
        #expect(try await model.supportsDataAttachmentType(.plainText) == false)

        // Verify OS 27.2 Transcript.DataAttachment image passes through OpenAIResponsesModel
        let encoded = try ImageEncoding.default.encode(cgImage: cgImage)
        let dataTranscript = Transcript(entries: [
          .prompt(
            .init(segments: [
              .text(.init(content: "Inspect data image")),
              .attachment(.init(content: .data(.init(contentType: .jpeg, content: encoded.data)), label: "Scan")),
            ]))
        ])
        let dataTransport = StubHTTPTransport([
          try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole)
        ])
        let dataModel = OpenAIResponsesModel(
          baseURL: try #require(URL(string: "https://api.openai.com/v1")),
          modelID: "gpt-5.2",
          authentication: .apiKey("sk-resp"),
          transport: dataTransport,
        )
        _ = try await LanguageModelSession(model: dataModel, transcript: dataTranscript).respond(to: "Go")
        let dataBody = try JSONObject.parse(try #require(dataTransport.recordedRequests[0].body))
        let firstInputParts = try #require(dataBody["input"]?.arrayValue?.first?["content"]?.arrayValue)
        #expect(firstInputParts.contains(where: { $0["type"] == .string("input_image") }))
      }
    #endif
  }

  @Test(
    "Honors ServerStoragePolicy .stored and .providerDefault, prunes orphan ToolPairing, and strips trailing dangling reasoning"
  )
  func storagePoliciesToolPairingAndDanglingReasoning() async throws {
    let basicFixture = try Fixtures.loadData(named: "openai-responses-basic-stream.sse")

    // .stored sends `store: true` and omits `include`
    let storedTransport = StubHTTPTransport([.stream(chunks: [basicFixture])])
    let storedModel = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      options: .init(storagePolicy: .stored),
      transport: storedTransport,
    )
    _ = try await LanguageModelSession(model: storedModel).respond(to: "Stored")
    let storedBody = try JSONObject.parse(try #require(storedTransport.recordedRequests[0].body))
    #expect(storedBody["store"] == .bool(true))
    #expect(storedBody["include"] == nil)

    // .providerDefault omits `store` and `include`
    let defaultTransport = StubHTTPTransport([.stream(chunks: [basicFixture])])
    let defaultModel = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      options: .init(storagePolicy: .providerDefault),
      transport: defaultTransport,
    )
    _ = try await LanguageModelSession(model: defaultModel).respond(to: "Default")
    let defaultBody = try JSONObject.parse(try #require(defaultTransport.recordedRequests[0].body))
    #expect(defaultBody["store"] == nil)
    #expect(defaultBody["include"] == nil)

    // ToolPairing + trailing dangling reasoning (reasoning followed by orphaned tool call -> reasoning becomes trailing and must be dropped!)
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
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      options: .init(storagePolicy: .notStored, replaysPriorTurnReasoning: true),
      transport: cleanTransport,
    )
    _ = try await LanguageModelSession(model: cleanModel, transcript: transcript).respond(to: "Next")
    let cleanBody = try JSONObject.parse(try #require(cleanTransport.recordedRequests[0].body))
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
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      transport: transport,
      tokenUsageObserver: { usage in
        observedUsage.withLock { $0.append(usage) }
      },
    )
    let session = LanguageModelSession(model: model)
    do {
      _ = try await session.respond(to: "Parse", generating: ResponsesReview.self)
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch is GeneratedContent.ParsingError {
      // expected
    }
    let recorded = observedUsage.withLock { $0 }
    #expect(
      recorded == [RemoteTokenUsage(inputTokens: 210, outputTokens: 55, cachedInputTokens: 80, reasoningTokens: 19)])
  }

  @Test("Replays same-origin encrypted reasoning across equivalent baseURL forms (without vs with /v1)")
  func replaysSameOriginAcrossEquivalentBaseURLs() async throws {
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
    // Model 1 uses baseURL WITHOUT `/v1` (`https://api.openai.com`).
    let transport1 = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-reasoning-and-tools.sse", chunking: .whole),
      .stream(chunks: [Data(round2Answer.utf8)]),
    ])
    let model1 = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      options: .init(storagePolicy: .notStored, replaysPriorTurnReasoning: true),
      transport: transport1,
    )
    let session1 = LanguageModelSession(model: model1, tools: [StockLookupTool()])
    _ = try await session1.respond(to: "Stock for A-42?")

    // Model 2 uses equivalent baseURL WITH `/v1` (`https://api.openai.com/v1`), resolving to the same endpoint.
    let transport2 = StubHTTPTransport([.stream(chunks: [Data(turn2Answer.utf8)])])
    let model2 = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      options: .init(storagePolicy: .notStored, replaysPriorTurnReasoning: true),
      transport: transport2,
    )
    let session2 = LanguageModelSession(model: model2, tools: [StockLookupTool()], transcript: session1.transcript)
    let reply = try await session2.respond(to: "Check again")
    #expect(reply.content == "Continued.")

    let req2Body = try JSONObject.parse(try #require(transport2.recordedRequests[0].body))
    let req2Input = try #require(req2Body["input"]?.arrayValue)
    let replayedReasoning = req2Input.first { $0["type"] == .string("reasoning") }
    #expect(replayedReasoning?["encrypted_content"] == .string("enc_blob_xyz"))
  }

  @Test("Exposes resolved public endpointURL and validates baseURL and modelID on Executor init")
  func exposesPublicEndpointURLAndValidatesConfiguration() throws {
    let bare = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com")),
      modelID: "gpt-5.2",
      authentication: .none,
    )
    #expect(bare.endpointURL.absoluteString == "https://api.openai.com/v1/responses")

    let v10 = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1.0")),
      modelID: "gpt-5.2",
      authentication: .none,
    )
    #expect(v10.endpointURL.absoluteString == "https://api.example.com/v1.0/responses")

    let v123 = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1.2.3")),
      modelID: "gpt-5.2",
      authentication: .none,
    )
    #expect(v123.endpointURL.absoluteString == "https://api.example.com/v1.2.3/responses")

    let malformedDot = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1..2")),
      modelID: "gpt-5.2",
      authentication: .none,
    )
    #expect(malformedDot.endpointURL.absoluteString == "https://api.example.com/v1..2/v1/responses")

    let azureExplicit = OpenAIResponsesModel(
      baseURL: try #require(
        URL(string: "https://my-resource.openai.azure.com/openai/responses?api-version=2025-04-01-preview#frag")
      ),
      modelID: "gpt-5.2",
      authentication: .none,
    )
    #expect(
      azureExplicit.endpointURL.absoluteString
        == "https://my-resource.openai.azure.com/openai/responses?api-version=2025-04-01-preview")

    // Invalid scheme rejected without leaking URL userinfo or query secrets into error diagnostics
    do {
      _ = try OpenAIResponsesModel.Executor(
        configuration: .init(
          baseURL: try #require(URL(string: "ftp://alice:top-secret@api.openai.com/v1?api_key=leak-me")),
          modelID: "gpt-5.2",
        )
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
      _ = try OpenAIResponsesModel.Executor(
        configuration: .init(baseURL: try #require(URL(string: "https://api.openai.com/v1")), modelID: "   \n ")
      )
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
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    _ = try await session.respond(to: "Blank effort", contextOptions: ContextOptions(reasoningLevel: .custom("  \t ")))
    _ = try await session.respond(
      to: "Trimmed effort",
      contextOptions: ContextOptions(reasoningLevel: .custom("  xhigh  ")),
    )

    let req1 = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let req2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    #expect(req1["reasoning"] == nil)
    #expect(req2["reasoning"]?["effort"] == .string("xhigh"))
  }

  @Test("Strips URL userinfo credentials before persisting rfm.origin into transcript metadata")
  func stripsUserinfoFromCanonicalOriginMetadata() async throws {
    let fixture = try Fixtures.loadData(named: "openai-responses-basic-stream.sse")
    let transport = StubHTTPTransport([.stream(chunks: [fixture])])
    let model = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://alice:super-secret@proxy.example.com/v1")),
      modelID: "gpt-5.2",
      authentication: .none,
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    _ = try await session.respond(to: "Hello")

    let originValues = session.transcript.compactMap { entry -> String? in
      guard case .response(let resp) = entry else { return nil }
      return try? resp.metadata["rfm.origin"]?.value(String.self)
    }
    #expect(originValues == ["https://proxy.example.com/v1/responses|responses|gpt-5.2"])
    #expect(originValues.allSatisfy { !$0.contains("alice") && !$0.contains("super-secret") })
  }
}
