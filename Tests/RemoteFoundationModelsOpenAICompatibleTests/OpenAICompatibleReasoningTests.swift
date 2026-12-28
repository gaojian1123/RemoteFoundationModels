import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Testing

private struct CompatiblePriceTool: Tool {
  let name = "lookup_price"
  let description = "Look up item price."

  @Generable
  struct Arguments {
    @Guide(description: "Item name")
    var item: String
  }

  func call(arguments: Arguments) async throws -> String {
    "{\"item\":\"\(arguments.item)\",\"price\":5}"
  }
}

@Suite("OpenAICompatible Chat Completions reasoning & replay")
struct OpenAICompatibleReasoningTests {
  @Test("Splits <think> across partial-tag single-byte chunk boundaries when extractsTaggedReasoning is enabled")
  func splitsTaggedReasoningAcrossChunkBoundaries() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-think-split.sse", chunking: .singleByte)
    ])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "deepseek-r1-local",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
        authentication: .none,
        transport: transport,
      ),
      compatible: .init(extractsTaggedReasoning: true),
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "Compute")
    #expect(response.content == "The answer is 7.")

    let thoughtText = session.transcript.compactMap { entry -> String? in
      guard case .reasoning(let reasoning) = entry else { return nil }
      return reasoning.segments.compactMap { seg -> String? in
        if case .text(let part) = seg { return part.content }
        return nil
      }.joined()
    }.joined()
    #expect(thoughtText == "Step 1: check math")
  }

  @Test("Preserves literal tags when disabled and when structured reasoning precedes opted-in tag extraction")
  func preservesLiteralTags() async throws {
    let disabledTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-think-split.sse", chunking: .whole)
    ])
    let disabledModel = OpenAIChatCompletionsModel.compatible(
      id: "plain-gateway",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
        authentication: .none,
        transport: disabledTransport,
      ),
    )
    let disabledReply = try await LanguageModelSession(model: disabledModel).respond(to: "Keep tags")
    #expect(disabledReply.content.contains("<think>Step 1: check math</think>"))

    let structuredSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning_content":"Structured thought"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"content":"<think>literal tag</think> answer"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let structuredTransport = StubHTTPTransport([.stream(chunks: [Data(structuredSSE.utf8)])])
    let structuredModel = OpenAIChatCompletionsModel.compatible(
      id: "deepseek-reasoner",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.deepseek.com/v1")),
        authentication: .apiKey("sk-test"),
        transport: structuredTransport,
      ),
      compatible: .init(extractsTaggedReasoning: true),
    )
    let structuredReply = try await LanguageModelSession(model: structuredModel).respond(to: "Explain")
    #expect(structuredReply.content == "<think>literal tag</think> answer")
  }

  @Test(
    "Late structured reasoning preserves an undecided tag prefix exactly once",
    arguments: [
      #""reasoning_content":"first""#,
      #""reasoning":"first""#,
    ],
    [
      ("<thi", "nk>literal</think>Done"),
      ("<think>", "literal</think>Done"),
      ("<think></think>", "Done"),
      ("<thinking></thinking>  ", "Done"),
    ],
  )
  func lateStructuredReasoning(_ field: String, fragments: (String, String)) async throws {
    let (prefix, suffix) = fragments
    let events = """
      data: {"choices":[{"delta":{"content":"\(prefix)"}}]}

      data: {"choices":[{"delta":{\(field)}}]}

      data: {"choices":[{"delta":{"reasoning":"second","content":"\(suffix)"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(events.utf8)])])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "test",
      endpoint: .openAI(authentication: .none, transport: transport),
      compatible: .init(extractsTaggedReasoning: true),
    )
    let answer = try await LanguageModelSession(model: model).respond(to: "Keep literal tags")
    #expect(answer.content == prefix + suffix)
  }

  @Test("Structured reasoning cannot split the closing tag of an already-emitted thought")
  func splitClosingTag() async throws {
    let events = """
      data: {"choices":[{"delta":{"content":"<thinking>one</thi"}}]}

      data: {"choices":[{"delta":{"reasoning":"two","content":"nking>OK"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(events.utf8)])])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "test",
      endpoint: .openAI(authentication: .none, transport: transport),
      compatible: .init(extractsTaggedReasoning: true),
    )
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Explain")
    #expect(answer.content == "OK")

    let thoughtText = session.transcript.compactMap { entry -> String? in
      guard case .reasoning(let reasoning) = entry else { return nil }
      return reasoning.segments.compactMap { seg -> String? in
        if case .text(let part) = seg { return part.content }
        return nil
      }.joined()
    }.joined()
    #expect(thoughtText == "onetwo")
  }

  @Test("Flushes unclosed opening prefix as answer text at EOF")
  func unclosedPrefixAtEOF() async throws {
    let events = """
      data: {"choices":[{"delta":{"content":"<thi"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(events.utf8)])])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "test",
      endpoint: .openAI(authentication: .none, transport: transport),
      compatible: .init(extractsTaggedReasoning: true),
    )
    let answer = try await LanguageModelSession(model: model).respond(to: "Short")
    #expect(answer.content == "<thi")
  }

  @Test("Replays DeepSeek reasoning_content across tool loops, scopes, and .disabled")
  func replaysDeepSeekReasoningContent() async throws {
    let round1ToolSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"<think>Check menu</think>"}}]}

      data: {"choices":[{"index":0,"delta":{"reasoning_content":"Need price lookup"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_ds_1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"latte\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let round2AnswerSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning_content":"Got price 5"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"content":"Latte is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let turn2AnswerSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Follow-up reply."},"finish_reason":"stop"}]}

      data: [DONE]

      """

    let transport = StubHTTPTransport([
      .stream(chunks: [Data(round1ToolSSE.utf8)]),
      .stream(chunks: [Data(round2AnswerSSE.utf8)]),
      .stream(chunks: [Data(turn2AnswerSSE.utf8)]),
    ])
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://api.deepseek.com/v1")),
      authentication: .apiKey("sk-ds"),
      transport: transport,
    )
    let model = OpenAIChatCompletionsModel.compatible(
      id: "deepseek-reasoner",
      endpoint: endpoint,
      compatible: .init(extractsTaggedReasoning: true),
    )
    let session = LanguageModelSession(model: model, tools: [CompatiblePriceTool()])
    let turn1 = try await session.respond(to: "How much is a latte?")
    #expect(turn1.content == "Latte is 5.")

    let turn2 = try await session.respond(to: "Thanks!")
    #expect(turn2.content == "Follow-up reply.")
    try #require(transport.recordedRequests.count == 3)

    // Active tool round replays both verbatim <think> block and reasoning_content under .auto.
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let req2Assistant = try #require(req2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(req2Assistant["content"] == .string("<think>Check menu</think>"))
    #expect(req2Assistant["reasoning_content"] == .string("Need price lookup"))

    // Next user turn prunes prior-turn reasoning under default .currentTurn scope.
    let req3 = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    for msg in try #require(req3["messages"]?.arrayValue) where msg["role"] == .string("assistant") {
      #expect(msg["content"]?.stringValue?.contains("Check menu") != true)
      #expect(msg["reasoning_content"] == nil)
    }

    // Explicit .allTurns + .reasoningContent replays prior turns without <think> prefix.
    let allTurnsTransport = StubHTTPTransport([.stream(chunks: [Data(turn2AnswerSSE.utf8)])])
    let allTurnsModel = OpenAIChatCompletionsModel.compatible(
      id: "deepseek-reasoner",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.deepseek.com/v1")),
        authentication: .apiKey("sk-ds"),
        transport: allTurnsTransport,
      ),
      compatible: .init(reasoningReplay: .replay(scope: .allTurns, dialect: .reasoningContent)),
    )
    let allTurnsSession = LanguageModelSession(
      model: allTurnsModel,
      tools: [CompatiblePriceTool()],
      transcript: session.transcript,
    )
    _ = try await allTurnsSession.respond(to: "Another turn")
    let allTurnsBody = try TestJSON.parse(try #require(allTurnsTransport.recordedRequests[0].body))
    let assistants = try #require(allTurnsBody["messages"]?.arrayValue).filter {
      $0["role"] == .string("assistant") && $0["reasoning_content"] != nil
    }
    #expect(!assistants.isEmpty)
    #expect(!assistants.contains { $0["content"]?.stringValue?.contains("Check menu") == true })

    // .disabled suppresses reasoning replay even within the active tool round.
    let disabledTransport = StubHTTPTransport([
      .stream(chunks: [Data(round1ToolSSE.utf8)]),
      .stream(chunks: [Data(round2AnswerSSE.utf8)]),
    ])
    let disabledModel = OpenAIChatCompletionsModel.compatible(
      id: "deepseek-reasoner",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.deepseek.com/v1")),
        authentication: .apiKey("sk-ds"),
        transport: disabledTransport,
      ),
      compatible: .init(extractsTaggedReasoning: true, reasoningReplay: .disabled),
    )
    _ = try await LanguageModelSession(model: disabledModel, tools: [CompatiblePriceTool()]).respond(to: "Latte?")
    let disabledReq2 = try TestJSON.parse(try #require(disabledTransport.recordedRequests[1].body))
    let disabledAssistant = try #require(
      disabledReq2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(disabledAssistant["reasoning_content"] == nil)
    #expect(disabledAssistant["content"]?.isNull == true)
  }

  @Test("Replays Groq/Ollama/vLLM reasoning dialect across unary and streaming turns")
  func replaysGenericReasoningDialect() async throws {
    let firstUnary =
      #"{"choices":[{"message":{"content":"Done","reasoning":"Explanation"},"finish_reason":"stop"}]}"#
    let secondUnary = #"{"choices":[{"message":{"content":"Next reply"},"finish_reason":"stop"}]}"#
    let transport = StubHTTPTransport([.json(body: firstUnary), .json(body: secondUnary)])

    let model = OpenAIChatCompletionsModel.compatible(
      id: "qwen3:8b",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "http://localhost:11434/v1")),
        authentication: .none,
        transport: transport,
      ),
      compatible: .init(reasoningReplay: .replay(scope: .allTurns, dialect: .reasoning)),
    )
    let session = LanguageModelSession(model: model)
    let first = try await session.respond(to: "First")
    #expect(first.content == "Done")
    let second = try await session.respond(to: "Second")
    #expect(second.content == "Next reply")

    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let assistant = try #require(req2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(assistant["reasoning"] == .string("Explanation"))
  }

  @Test(
    "Replays Gemini thought_signature on same origin, substitutes placeholder on foreign origin, and strips under .auto"
  )
  func replaysGoogleThoughtSignatureAndIsolatesOrigin() async throws {
    let toolRoundSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_g_1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"mocha\\"}"},"extra_content":{"google":{"thought_signature":"sig-gemini-123"}}},{"index":0,"id":"call_g_2","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"tea\\"}"},"extra_content":{"google":{"thought_signature":"sig-gemini-456"}}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let finalSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Both cost 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(toolRoundSSE.utf8)]),
      .stream(chunks: [Data(finalSSE.utf8)]),
    ])
    let geminiModel = OpenAIChatCompletionsModel.compatible(
      id: "gemini-3-pro",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")),
        authentication: .apiKey("sk-gem"),
        transport: transport,
      ),
      compatible: .init(reasoningReplay: .replay(dialect: .googleThoughtSignature)),
    )
    let session = LanguageModelSession(model: geminiModel, tools: [CompatiblePriceTool()])
    let reply = try await session.respond(to: "Mocha and tea?")
    #expect(reply.content == "Both cost 5.")

    // Same-origin colliding-index tool calls each preserve their distinct thought_signature!
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let req2Assistant = try #require(req2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(
      req2Assistant["tool_calls"]?[0]?["extra_content"]?["google"]?["thought_signature"] == .string("sig-gemini-123"))
    #expect(
      req2Assistant["tool_calls"]?[1]?["extra_content"]?["google"]?["thought_signature"] == .string("sig-gemini-456"))

    // Foreign origin with explicit .googleThoughtSignature substitutes skip_thought_signature_validator on first call.
    let foreignTransport = StubHTTPTransport([.stream(chunks: [Data(finalSSE.utf8)])])
    let foreignModel = OpenAIChatCompletionsModel.compatible(
      id: "gemini-4-flash",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")),
        authentication: .apiKey("sk-gem"),
        transport: foreignTransport,
      ),
      compatible: .init(reasoningReplay: .replay(scope: .allTurns, dialect: .googleThoughtSignature)),
    )
    let foreignSession = LanguageModelSession(
      model: foreignModel,
      tools: [CompatiblePriceTool()],
      transcript: session.transcript,
    )
    _ = try await foreignSession.respond(to: "Follow up")
    let foreignReq = try TestJSON.parse(try #require(foreignTransport.recordedRequests[0].body))
    let foreignAssistant = try #require(
      foreignReq["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(
      foreignAssistant["tool_calls"]?[0]?["extra_content"]?["google"]?["thought_signature"]
        == .string("skip_thought_signature_validator"))
    #expect(foreignAssistant["tool_calls"]?[1]?["extra_content"] == nil)

    // Foreign origin with .auto strips thought_signature completely.
    let autoTransport = StubHTTPTransport([.stream(chunks: [Data(finalSSE.utf8)])])
    let autoModel = OpenAIChatCompletionsModel.compatible(
      id: "gpt-6-luna",
      endpoint: .openAI(authentication: .apiKey("sk-oa"), transport: autoTransport),
      compatible: .init(reasoningReplay: .replay(scope: .allTurns, dialect: .auto)),
    )
    let autoSession = LanguageModelSession(
      model: autoModel,
      tools: [CompatiblePriceTool()],
      transcript: session.transcript,
    )
    _ = try await autoSession.respond(to: "Summarize")
    let autoReq = try TestJSON.parse(try #require(autoTransport.recordedRequests[0].body))
    let autoAssistant = try #require(autoReq["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(autoAssistant["tool_calls"]?[0]?["extra_content"] == nil)
    #expect(autoAssistant["tool_calls"]?[1]?["extra_content"] == nil)
  }

  @Test("Automatic replay retains mixed reasoning and message-level Google thought_signature")
  func automaticMixedReasoningAndMessageSignature() async throws {
    let first =
      #"{"choices":[{"message":{"content":"Done","reasoning":"Explanation","extra_content":{"google":{"thought_signature":"same-origin"}}},"finish_reason":"stop"}]}"#
    let second = #"{"choices":[{"message":{"content":"Second"},"finish_reason":"stop"}]}"#
    let transport = StubHTTPTransport([.json(body: first), .json(body: second)])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "gemini-compat",
      endpoint: .openAI(authentication: .none, transport: transport),
      compatible: .init(reasoningReplay: .replay(scope: .allTurns, dialect: .auto)),
    )
    let session = LanguageModelSession(model: model)
    _ = try await session.respond(to: "First")
    _ = try await session.respond(to: "Next")

    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let assistant = try #require(req2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(assistant["reasoning"] == .string("Explanation"))
    #expect(assistant["extra_content"]?["google"]?["thought_signature"] == .string("same-origin"))
  }

  @Test(
    "Automatic replay places message-level Google thought_signature on first tool call with or without reasoning",
    arguments: [true, false],
  )
  func automaticMessageLevelSignatureOnToolCall(hasReasoning: Bool) async throws {
    let reasoning = hasReasoning ? #""reasoning":"Look up price","# : ""
    let body =
      #"{"choices":[{"message":{\#(reasoning)"extra_content":{"google":{"thought_signature":"same-origin"}},"tool_calls":[{"id":"price","function":{"name":"lookup_price","arguments":"{\"item\":\"mocha\"}"}}]},"finish_reason":"tool_calls"}]}"#
    let transport = StubHTTPTransport([.json(body: body), try .sseFixture(named: "openai-chat-basic-stream.sse")])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "test",
      endpoint: .openAI(authentication: .none, transport: transport),
    )
    _ = try await LanguageModelSession(model: model, tools: [CompatiblePriceTool()]).respond(to: "Price?")
    try #require(transport.recordedRequests.count == 2)
    let next = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let assistant = try #require(next["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    if hasReasoning {
      #expect(assistant["reasoning"] == .string("Look up price"))
    }
    #expect(assistant["tool_calls"]?[0]?["extra_content"]?["google"]?["thought_signature"] == .string("same-origin"))
  }

  @Test(
    "Tool signatures obey replay scope without dropping paired calls or results",
    arguments: [
      OpenAIChatCompletionsModel.CompatibleOptions.ReasoningReplay.replay(),
      .replay(dialect: .googleThoughtSignature),
      .replay(scope: .allTurns),
      .disabled,
    ],
  )
  func toolSignatureScope(_ replay: OpenAIChatCompletionsModel.CompatibleOptions.ReasoningReplay) async throws {
    let call =
      #"{"choices":[{"message":{"tool_calls":[{"id":"price","type":"function","function":{"name":"lookup_price","arguments":"{\"item\":\"tea\"}"},"extra_content":{"google":{"thought_signature":"signed"}}}]},"finish_reason":"tool_calls"}]}"#
    let answer = #"{"choices":[{"message":{"content":"Done"},"finish_reason":"stop"}]}"#
    let transport = StubHTTPTransport([.json(body: call), .json(body: answer), .json(body: answer)])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "test",
      endpoint: .openAI(authentication: .none, transport: transport),
      compatible: .init(reasoningReplay: replay),
    )
    let session = LanguageModelSession(model: model, tools: [CompatiblePriceTool()])
    _ = try await session.respond(to: "Price of tea?")
    _ = try await session.respond(to: "Thanks")

    let requests = transport.recordedRequests
    try #require(requests.count == 3)
    for index in [1, 2] {
      let body = try TestJSON.parse(try #require(requests[index].body))
      let messages = try #require(body["messages"]?.arrayValue)
      let tool = try #require(messages.first { $0["tool_calls"]?[0]?["id"] == .string("price") })
      #expect(messages.contains { $0["tool_call_id"] == .string("price") })
      let signature = tool["tool_calls"]?[0]?["extra_content"]?["google"]?["thought_signature"]
      let expected = index == 1 ? replay != .disabled : replay == .replay(scope: .allTurns)
      #expect(signature == (expected ? .string("signed") : nil))
    }
  }

  @Test(
    "Stripping <think> blocks omits stale citation offsets while unmodified or prefix-buffered turns keep UTF-8 spans")
  func taggedReasoningSuppressesStaleCitationOffsets() async throws {
    let rewrittenResponse =
      #"{"choices":[{"message":{"content":"<think>Internal reasoning</think>\nSwift 6.4 ships cleanly.","annotations":[{"type":"url_citation","url_citation":{"url":"https://swift.org","title":"Swift","start_index":33,"end_index":42}}]},"finish_reason":"stop"}]}"#
    // Leading `<` chunk is held by the tag splitter and flushed unchanged on chunk 2: citation offsets must stay intact.
    let prefixBufferedSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"<"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"content":" 5ms latency","annotations":[{"type":"url_citation","url_citation":{"url":"https://swift.org","title":"Swift","start_index":0,"end_index":5}}]},"finish_reason":"stop"}]}

      data: [DONE]

      """
    // Combined structured reasoning + untouched content in one frame also preserves citation offsets.
    let structuredPlusContentResponse =
      #"{"choices":[{"message":{"reasoning_content":"Checked docs.","content":"Swift 6.4 ships cleanly.","annotations":[{"type":"url_citation","url_citation":{"url":"https://swift.org","title":"Swift","start_index":0,"end_index":9}}]},"finish_reason":"stop"}]}"#
    let transport = StubHTTPTransport([
      .json(body: rewrittenResponse),
      .stream(chunks: [Data(prefixBufferedSSE.utf8)]),
      .json(body: structuredPlusContentResponse),
    ])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "search-think-model",
      endpoint: .openAI(authentication: .none, transport: transport),
      compatible: .init(extractsTaggedReasoning: true),
    )
    let rewrittenSession = LanguageModelSession(model: model)
    let rewrittenReply = try await rewrittenSession.respond(to: "Tell me about Swift")
    #expect(rewrittenReply.content == "Swift 6.4 ships cleanly.")

    let unmodifiedSession = LanguageModelSession(model: model)
    let unmodifiedReply = try await unmodifiedSession.respond(to: "Latency?")
    #expect(unmodifiedReply.content == "< 5ms latency")

    let combinedSession = LanguageModelSession(model: model)
    let combinedReply = try await combinedSession.respond(to: "Docs?")
    #expect(combinedReply.content == "Swift 6.4 ships cleanly.")

    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        let rewrittenCitations = try rewrittenSession.transcript.compactMap { entry -> ResponseCitations? in
          guard case .data(let dataEntry) = entry, dataEntry.contentType == ResponseCitations.contentType else {
            return nil
          }
          return try ResponseCitations(dataEntry)
        }
        try #require(rewrittenCitations.count == 1)
        try #require(rewrittenCitations[0].citations.count == 1)
        #expect(rewrittenCitations[0].citations[0].kind == .url(url: "https://swift.org", title: "Swift"))
        #expect(rewrittenCitations[0].citations[0].utf8StartIndex == nil)
        #expect(rewrittenCitations[0].citations[0].utf8EndIndex == nil)

        let unmodifiedCitations = try unmodifiedSession.transcript.compactMap { entry -> ResponseCitations? in
          guard case .data(let dataEntry) = entry, dataEntry.contentType == ResponseCitations.contentType else {
            return nil
          }
          return try ResponseCitations(dataEntry)
        }
        try #require(unmodifiedCitations.count == 1)
        try #require(unmodifiedCitations[0].citations.count == 1)
        #expect(unmodifiedCitations[0].citations[0].utf8StartIndex == 0)
        #expect(unmodifiedCitations[0].citations[0].utf8EndIndex == 5)

        let combinedCitations = try combinedSession.transcript.compactMap { entry -> ResponseCitations? in
          guard case .data(let dataEntry) = entry, dataEntry.contentType == ResponseCitations.contentType else {
            return nil
          }
          return try ResponseCitations(dataEntry)
        }
        try #require(combinedCitations.count == 1)
        try #require(combinedCitations[0].citations.count == 1)
        #expect(combinedCitations[0].citations[0].utf8StartIndex == 0)
        #expect(combinedCitations[0].citations[0].utf8EndIndex == 9)
      }
    #endif
  }

  @Generable
  struct LengthBoundedReply {
    @Guide(description: "Short tag")
    var tag: String
  }

  @Test(
    "Terminal flush policy withholds buffered prefix on premature EOF, content_filter, and structured length while preserving length-limited plain text"
  )
  func prematureEOFDoesNotFlushBufferedTagPrefix() async throws {
    let truncatedSSE = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"<thi\"},\"finish_reason\":null}]}\n\n"
    let lengthLimitedPlainSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"<thi"},"finish_reason":"length"}]}

      data: [DONE]

      """
    let filteredUnary = #"{"choices":[{"message":{"content":"<thi"},"finish_reason":"content_filter"}]}"#
    let structuredLengthSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"<thi"},"finish_reason":"length"}]}

      data: [DONE]

      """
    let toolLengthSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"<thi","tool_calls":[{"index":0,"id":"call_len","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"tea\\"}"}}]},"finish_reason":"length"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(truncatedSSE.utf8)]),
      .stream(chunks: [Data(lengthLimitedPlainSSE.utf8)]),
      .json(body: filteredUnary),
      .stream(chunks: [Data(structuredLengthSSE.utf8)]),
      .stream(chunks: [Data(toolLengthSSE.utf8)]),
    ])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "tag-model",
      endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(execution: .init(retryPolicy: .disabled)),
      compatible: .init(extractsTaggedReasoning: true),
    )

    var yieldedChunks: [String] = []
    do {
      for try await snapshot in LanguageModelSession(model: model).streamResponse(to: "Test premature EOF")
      where !snapshot.content.isEmpty {
        yieldedChunks.append(snapshot.content)
      }
      Issue.record("Expected RemoteModelError.streamInterrupted")
    } catch RemoteModelError.streamInterrupted {}
    #expect(yieldedChunks.isEmpty)

    let partialReply = try await LanguageModelSession(model: model).respond(to: "Short reply")
    #expect(partialReply.content == "<thi")

    var filteredChunks: [String] = []
    do {
      for try await snapshot in LanguageModelSession(model: model).streamResponse(to: "Blocked")
      where !snapshot.content.isEmpty {
        filteredChunks.append(snapshot.content)
      }
      Issue.record("Expected LanguageModelError.guardrailViolation")
    } catch LanguageModelError.guardrailViolation {}
    #expect(filteredChunks.isEmpty)

    var structuredSnapshots = 0
    do {
      for try await _ in LanguageModelSession(model: model).streamResponse(
        to: "Cut-off JSON", generating: LengthBoundedReply.self,
      ) {
        structuredSnapshots += 1
      }
      Issue.record("Expected GeneratedContent.ParsingError for cut-off structured output")
    } catch is GeneratedContent.ParsingError {}
    #expect(structuredSnapshots == 0)

    var toolLengthChunks: [String] = []
    do {
      for try await snapshot in LanguageModelSession(model: model, tools: [CompatiblePriceTool()])
        .streamResponse(to: "Cut-off tool")
      where !snapshot.content.isEmpty {
        toolLengthChunks.append(snapshot.content)
      }
      Issue.record("Expected RemoteModelError.streamInterrupted for length-limited tool turn")
    } catch RemoteModelError.streamInterrupted {}
    #expect(toolLengthChunks.isEmpty)
  }
}
