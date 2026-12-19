import Foundation
import FoundationModels
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

private struct EchoPriceTool: Tool {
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

@Suite("OpenAIChatCompletionsModel Reasoning & Replay")
struct OpenAIChatCompletionsReasoningTests {
  @Test("Splits <think> across partial-tag chunk boundaries when structured reasoning is absent")
  func splitsTaggedReasoningAcrossChunkBoundaries() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-think-split.sse", chunking: .singleByte)
    ])
    let model = OpenAIChatCompletionsModel(
      id: "deepseek-r1-local",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        authentication: .none,
        transport: transport,
      ),
      options: .init(compatibility: .init(extractsTaggedReasoning: true)),
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "Compute")
    #expect(response.content == "The answer is 7.")

    let reasoningEntries = session.transcript.compactMap { entry -> Transcript.Reasoning? in
      if case .reasoning(let r) = entry { return r }
      return nil
    }
    #expect(reasoningEntries.count == 1)
    let thoughtText = reasoningEntries[0].segments.compactMap { seg -> String? in
      if case .text(let t) = seg { return t.content }
      return nil
    }.joined()
    #expect(thoughtText == "Step 1: check math")
  }

  @Test("Preserves literal tags by default and when structured reasoning precedes opted-in tag extraction")
  func preservesLiteralTags() async throws {
    let disabledTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-think-split.sse", chunking: .whole)
    ])
    let disabledModel = OpenAIChatCompletionsModel(
      id: "plain-model",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        authentication: .none,
        transport: disabledTransport,
      ),
    )
    let disabledSession = LanguageModelSession(model: disabledModel)
    let disabledReply = try await disabledSession.respond(to: "Keep tags")
    #expect(disabledReply.content.contains("<think>Step 1: check math</think>"))

    // Case 2: Structured `reasoning_content` present -> literal `<think>` in content stays in answer
    let structuredSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning_content":"Structured thought"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"content":"<think>literal tag</think> answer"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let structuredTransport = StubHTTPTransport([
      .stream(chunks: [Data(structuredSSE.utf8)])
    ])
    let structuredModel = OpenAIChatCompletionsModel(
      id: "deepseek-reasoner",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.deepseek.com/v1")),
        authentication: .apiKey("sk-test"),
        transport: structuredTransport,
      ),
      options: .init(compatibility: .init(extractsTaggedReasoning: true)),
    )
    let structuredSession = LanguageModelSession(model: structuredModel)
    let structuredReply = try await structuredSession.respond(to: "Explain")
    #expect(structuredReply.content == "<think>literal tag</think> answer")
  }

  @Test(
    "Late structured reasoning preserves an undecided tag prefix exactly once",
    arguments: [
      #""reasoning_content":"first""#,
      #""reasoning":"first""#,
      #""reasoning_details":[{"type":"reasoning.text","text":"first"}]"#,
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
    let model = OpenAIChatCompletionsModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(compatibility: .init(extractsTaggedReasoning: true)),
    )
    let answer = try await LanguageModelSession(model: model).respond(to: "Keep literal tags")
    #expect(answer.content == prefix + suffix)
  }

  @Test("Structured reasoning cannot split the closing tag of an already emitted thought")
  func splitClosingTag() async throws {
    let events = """
      data: {"choices":[{"delta":{"content":"<thinking>one</thi"}}]}

      data: {"choices":[{"delta":{"reasoning":"two","content":"nking>OK"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(events.utf8)])])
    let model = OpenAIChatCompletionsModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(compatibility: .init(extractsTaggedReasoning: true)),
    )
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Explain")
    #expect(answer.content == "OK")
    let thoughts = session.transcript.compactMap { entry -> Transcript.Reasoning? in
      guard case .reasoning(let thought) = entry else { return nil }
      return thought
    }
    let text = thoughts.flatMap(\.segments).compactMap { segment -> String? in
      guard case .text(let part) = segment else { return nil }
      return part.content
    }.joined()
    #expect(text == "onetwo")
  }

  @Test(
    "Automatic replay keeps tagged and structured reasoning together within the active tool turn"
  )
  func replaysCurrentTurnAndPrunesPriorTurns() async throws {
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
    let model = OpenAIChatCompletionsModel(
      id: "deepseek-reasoner",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.deepseek.com/v1")),
        authentication: .apiKey("sk-ds"),
        transport: transport,
      ),
      options: .init(compatibility: .init(extractsTaggedReasoning: true)),
    )
    let session = LanguageModelSession(model: model, tools: [EchoPriceTool()])
    let turn1 = try await session.respond(to: "How much is a latte?")
    #expect(turn1.content == "Latte is 5.")

    let turn2 = try await session.respond(to: "Thanks!")
    #expect(turn2.content == "Follow-up reply.")

    #expect(transport.recordedRequests.count == 3)

    // The provider sent both forms in the same assistant turn.
    let req2Body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let req2Messages = try #require(req2Body["messages"]?.arrayValue)
    let req2Assistant = try #require(req2Messages.first(where: { $0["role"] == .string("assistant") })?.objectValue)
    #expect(req2Assistant["content"] == .string("<think>Check menu</think>"))
    #expect(req2Assistant["reasoning_content"] == .string("Need price lookup"))

    // Request 3 (Turn 2 after a new user prompt): prior-turn reasoning MUST be pruned by default!
    let req3Body = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    let req3Messages = try #require(req3Body["messages"]?.arrayValue)
    for msg in req3Messages where msg["role"] == .string("assistant") {
      #expect(msg["content"]?.stringValue?.contains("Check menu") != true)
      #expect(msg["reasoning_content"] == nil)
    }

    // All-turn replay keeps prior reasoning on the same origin.
    let replayTransport = StubHTTPTransport([
      .stream(chunks: [Data(turn2AnswerSSE.utf8)])
    ])
    let replayModel = OpenAIChatCompletionsModel(
      id: "deepseek-reasoner",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.deepseek.com/v1")),
        authentication: .apiKey("sk-ds"),
        transport: replayTransport,
      ),
      options: .init(reasoningReplay: .replay(scope: .allTurns, dialect: .reasoningContent)),
    )
    let replaySession = LanguageModelSession(
      model: replayModel,
      tools: [EchoPriceTool()],
      transcript: session.transcript,
    )
    _ = try await replaySession.respond(to: "Another turn")
    let replayBody = try TestJSON.parse(try #require(replayTransport.recordedRequests[0].body))
    let replayMessages = try #require(replayBody["messages"]?.arrayValue)
    let assistantWithReasoning = replayMessages.filter {
      $0["role"] == .string("assistant") && $0["reasoning_content"] != nil
    }
    #expect(!assistantWithReasoning.isEmpty)
    #expect(!assistantWithReasoning.contains { $0["content"]?.stringValue?.contains("Check menu") == true })
  }

  @Test("Merges signed OpenRouter details and suppresses reasoning when replay is disabled")
  func mergesOpenRouterReasoningDetailsAndFiltersUnsigned() async throws {
    let finalSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Done."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-openrouter-reasoning.sse", chunking: .splitUTF8AndCRLF),
      .stream(chunks: [Data(finalSSE.utf8)]),
    ])
    let model = OpenAIChatCompletionsModel(
      id: "anthropic/claude-opus",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://openrouter.ai/api/v1")),
        authentication: .apiKey("sk-or"),
        transport: transport,
      ),
      options: .init(reasoningReplay: .replay(dialect: .reasoning)),
    )
    let session = LanguageModelSession(model: model, tools: [EchoPriceTool()])
    let reply = try await session.respond(to: "Espresso price?")
    #expect(reply.content == "Done.")

    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let req2Messages = try #require(req2["messages"]?.arrayValue)
    let assistant = try #require(req2Messages.first(where: { $0["role"] == .string("assistant") })?.objectValue)
    let details = try #require(assistant["reasoning_details"]?.arrayValue)
    // Unsigned `r1` for anthropic-claude-v1 must be dropped; signed `r2` merged across chunks must be preserved!
    #expect(details.count == 1)
    #expect(details[0]["id"] == .string("r2"))
    #expect(details[0]["text"] == .string("Signed thought"))
    #expect(details[0]["signature"] == .string("sig-valid"))

    // Verify the same active tool round with replay disabled, not just an already-pruned prior turn.
    let notSentTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-openrouter-reasoning.sse"),
      .stream(chunks: [Data(finalSSE.utf8)]),
    ])
    let notSentModel = OpenAIChatCompletionsModel(
      id: "anthropic/claude-opus",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://openrouter.ai/api/v1")),
        authentication: .apiKey("sk-or"),
        transport: notSentTransport,
      ),
      options: .init(reasoningReplay: .disabled),
    )
    let notSentSession = LanguageModelSession(
      model: notSentModel,
      tools: [EchoPriceTool()],
    )
    _ = try await notSentSession.respond(to: "Continue")
    let notSentBody = try TestJSON.parse(try #require(notSentTransport.recordedRequests.last?.body))
    let message = try #require(notSentBody["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(message["tool_calls"]?.arrayValue?.count == 1)
    #expect(message["reasoning"] == nil)
    #expect(message["reasoning_content"] == nil)
    #expect(message["reasoning_details"] == nil)
  }

  @Test("Automatic replay retains mixed reasoning and Google signatures on ordinary messages")
  func automaticPriorMessageSignature() async throws {
    let first =
      #"{"choices":[{"message":{"content":"Done","reasoning":"Explanation","extra_content":{"google":{"thought_signature":"same-origin"}}},"finish_reason":"stop"}]}"#
    let transport = StubHTTPTransport([.json(body: first), try .sseFixture(named: "openai-chat-basic-stream.sse")])
    let model = OpenAIChatCompletionsModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    let session = LanguageModelSession(model: model)
    _ = try await session.respond(to: "First")
    _ = try await session.respond(to: "Next")
    try #require(transport.recordedRequests.count == 2)
    let next = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let assistant = try #require(next["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(assistant["reasoning"] == .string("Explanation"))
    #expect(assistant["extra_content"]?["google"]?["thought_signature"] == .string("same-origin"))
  }

  @Test("Automatic replay retains Google signatures with or without textual reasoning", arguments: [true, false])
  func automaticMessageSignature(hasReasoning: Bool) async throws {
    let reasoning = hasReasoning ? #""reasoning":"Look up price","# : ""
    let body =
      #"{"choices":[{"message":{\#(reasoning)"extra_content":{"google":{"thought_signature":"same-origin"}},"tool_calls":[{"id":"price","function":{"name":"lookup_price","arguments":"{\"item\":\"mocha\"}"}}]},"finish_reason":"tool_calls"}]}"#
    let transport = StubHTTPTransport([.json(body: body), try .sseFixture(named: "openai-chat-basic-stream.sse")])
    let model = OpenAIChatCompletionsModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    _ = try await LanguageModelSession(model: model, tools: [EchoPriceTool()]).respond(to: "Price?")
    try #require(transport.recordedRequests.count == 2)
    let next = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let assistant = try #require(next["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    if hasReasoning { #expect(assistant["reasoning"] == .string("Look up price")) }
    #expect(assistant["tool_calls"]?[0]?["extra_content"]?["google"]?["thought_signature"] == .string("same-origin"))
  }

  @Test(
    "Tool signatures follow replay scope without dropping paired calls or results",
    arguments: [
      OpenAIChatCompletionsModel.ReasoningReplay.replay(),
      .replay(dialect: .googleThoughtSignature),
      .replay(scope: .allTurns),
      .disabled,
    ],
  )
  func toolSignatureScope(_ replay: OpenAIChatCompletionsModel.ReasoningReplay) async throws {
    let call =
      #"{"choices":[{"message":{"tool_calls":[{"id":"price","type":"function","function":{"name":"lookup_price","arguments":"{\"item\":\"tea\"}"},"extra_content":{"google":{"thought_signature":"signed"}}}]},"finish_reason":"tool_calls"}]}"#
    let answer = #"{"choices":[{"message":{"content":"Done"},"finish_reason":"stop"}]}"#
    let transport = StubHTTPTransport([.json(body: call), .json(body: answer), .json(body: answer)])
    let model = OpenAIChatCompletionsModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(reasoningReplay: replay),
    )
    let session = LanguageModelSession(model: model, tools: [EchoPriceTool()])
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
    "Replays Gemini googleThoughtSignature on same origin and substitutes skip_thought_signature_validator on foreign tool calls"
  )
  func replaysGoogleThoughtSignatureAndIsolatesCanonicalOrigin() async throws {
    let toolRoundSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_g_1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"mocha\\"}"},"extra_content":{"google":{"thought_signature":"sig-gemini-123"}}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let finalSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Mocha costs 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(toolRoundSSE.utf8)]),
      .stream(chunks: [Data(finalSSE.utf8)]),
    ])
    let geminiModel = OpenAIChatCompletionsModel(
      id: "gemini-3-pro",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")),
        authentication: .apiKey("sk-gem"),
        transport: transport,
      ),
      options: .init(reasoningReplay: .replay(dialect: .googleThoughtSignature)),
    )
    let session = LanguageModelSession(model: geminiModel, tools: [EchoPriceTool()])
    let reply = try await session.respond(to: "Mocha?")
    #expect(reply.content == "Mocha costs 5.")

    // Same-origin tool loop replays the exact `thought_signature`
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let req2Assistant = try #require(
      req2["messages"]?.arrayValue?.first(where: { $0["role"] == .string("assistant") })?.objectValue)
    let req2Call0 = try #require(req2Assistant["tool_calls"]?.arrayValue?.first?.objectValue)
    #expect(req2Call0["extra_content"]?["google"]?["thought_signature"] == .string("sig-gemini-123"))

    // Switch to a DIFFERENT modelID (foreign `canonicalOrigin`) using `.googleThoughtSignature`:
    // MUST NOT leak `sig-gemini-123`; MUST substitute `"skip_thought_signature_validator"`!
    let foreignTransport = StubHTTPTransport([
      .stream(chunks: [Data(finalSSE.utf8)])
    ])
    let foreignModel = OpenAIChatCompletionsModel(
      id: "gemini-4-flash",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")),
        authentication: .apiKey("sk-gem"),
        transport: foreignTransport,
      ),
      options: .init(reasoningReplay: .replay(scope: .allTurns, dialect: .googleThoughtSignature)),
    )
    let foreignSession = LanguageModelSession(
      model: foreignModel,
      tools: [EchoPriceTool()],
      transcript: session.transcript,
    )
    _ = try await foreignSession.respond(to: "Another question")
    let foreignReq = try TestJSON.parse(try #require(foreignTransport.recordedRequests[0].body))
    let foreignAssistant = try #require(
      foreignReq["messages"]?.arrayValue?.first(where: { $0["role"] == .string("assistant") })?.objectValue)
    let foreignCall0 = try #require(foreignAssistant["tool_calls"]?.arrayValue?.first?.objectValue)
    #expect(
      foreignCall0["extra_content"]?["google"]?["thought_signature"] == .string("skip_thought_signature_validator"))

    // Switch to a non-Google OpenAI endpoint with `.auto`: foreign `sig-gemini-123` MUST be completely stripped!
    let openaiTransport = StubHTTPTransport([
      .stream(chunks: [Data(finalSSE.utf8)])
    ])
    let openaiModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .openAI(
        authentication: .apiKey("sk-oa"),
        transport: openaiTransport,
      ),
      options: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    let openaiSession = LanguageModelSession(
      model: openaiModel,
      tools: [EchoPriceTool()],
      transcript: session.transcript,
    )
    _ = try await openaiSession.respond(to: "Summarize")
    let openaiReq = try TestJSON.parse(try #require(openaiTransport.recordedRequests[0].body))
    let openaiAssistant = try #require(
      openaiReq["messages"]?.arrayValue?.first(where: { $0["role"] == .string("assistant") })?.objectValue)
    let openaiCall0 = try #require(openaiAssistant["tool_calls"]?.arrayValue?.first?.objectValue)
    #expect(openaiCall0["extra_content"] == nil)
  }
}
