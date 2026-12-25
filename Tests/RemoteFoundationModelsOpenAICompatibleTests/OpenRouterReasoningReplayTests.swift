import CoreGraphics
import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Testing

private struct OpenRouterPriceTool: Tool {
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

@Suite("OpenRouter reasoning replay and served-model Canonical Origin isolation")
struct OpenRouterReasoningReplayTests {
  @Test(
    "Pinned Chat Completions merges streaming reasoning_details, filters unsigned Anthropic entries, and replays on same-model provider routing",
    arguments: [FixtureChunkingMode.singleByte, .splitUTF8AndCRLF],
  )
  func pinnedChatMergesAndFiltersAnthropicReasoningDetails(chunking: FixtureChunkingMode) async throws {
    let finalSSE = """
      : OPENROUTER PROCESSING

      data: {"model":"anthropic/claude-opus","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Espresso is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-openrouter-reasoning.sse", chunking: chunking),
      .stream(chunks: [Data(finalSSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-test"),
      transport: transport,
    )
    let model = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-opus",
      endpoint: endpoint,
      openRouter: .init(
        provider: .init(order: ["anthropic"], allowFallbacks: false, zdr: true)
      ),
    )

    let session = LanguageModelSession(model: model, tools: [OpenRouterPriceTool()])
    let reply = try await session.respond(to: "Espresso price?")
    #expect(reply.content == "Espresso is 5.")

    let streamedThought = session.transcript.compactMap { entry -> String? in
      guard case .reasoning(let reasoning) = entry else { return nil }
      return reasoning.segments.compactMap { segment -> String? in
        if case .text(let part) = segment { return part.content }
        return nil
      }.joined()
    }.joined()
    #expect(streamedThought.contains("Unsigned"))
    #expect(streamedThought.contains("Signed"))

    try #require(transport.recordedRequests.count == 2)
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(req2["provider"]?["order"] == .array([.string("anthropic")]))
    #expect(req2["provider"]?["allow_fallbacks"] == .bool(false))
    #expect(req2["provider"]?["zdr"] == .bool(true))

    let assistant = try #require(
      req2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") }
    )
    let details = try #require(assistant["reasoning_details"]?.arrayValue)
    #expect(details.count == 1)
    #expect(details[0]["type"] == .string("reasoning.text"))
    #expect(details[0]["id"] == .string("r2"))
    #expect(details[0]["format"] == .string("anthropic-claude-v1"))
    #expect(details[0]["text"] == .string("Signed thought"))
    #expect(details[0]["signature"] == .string("sig-valid"))
  }

  @Test(
    "Filters unsigned google-gemini-v1 reasoning.text while preserving signed, summary, encrypted, and late-signature chunks"
  )
  func filtersUnsignedGoogleGeminiAndPreservesSummaryAndEncrypted() async throws {
    let toolRoundSSE = """
      : OPENROUTER PROCESSING

      data: {"model":"google/gemini-2.5-pro","provider":"Google","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","index":0,"id":"g_null","format":"google-gemini-v1","text":"Null sig","signature":null},{"type":"reasoning.text","index":1,"id":"g_blank","format":"google-gemini-v1","text":"Blank sig","signature":"   "},{"type":"reasoning.text","index":2,"id":"g_signed","format":"google-gemini-v1","text":"Check "},{"type":"reasoning.summary","index":3,"id":"g_sum","format":"google-gemini-v1","summary":"Sum "},{"type":"reasoning.encrypted","index":4,"id":"g_enc","format":"google-gemini-v1","data":"AAA"}]},"finish_reason":null}]}

      data: {"model":"google/gemini-2.5-pro","provider":"Google","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","index":2,"text":"price","signature":"sig-gem-ok"},{"type":"reasoning.summary","index":3,"id":"g_sum","format":"google-gemini-v1","summary":"mary"},{"type":"reasoning.encrypted","index":4,"id":"g_enc","format":"google-gemini-v1","data":"BBB"}]},"finish_reason":null}]}

      data: {"model":"google/gemini-2.5-pro","provider":"Google","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_g1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"matcha\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let unaryFinal =
      #"{"model":"google/gemini-2.5-pro","provider":"Google","choices":[{"message":{"content":"Matcha is 5.","reasoning_details":[{"type":"reasoning.text","index":0,"id":"u1","format":"google-gemini-v1","text":"Unary unsigned"},{"type":"reasoning.text","index":1,"id":"u2","format":"google-gemini-v1","text":"Unary signed","signature":"sig-unary"}]},"finish_reason":"stop"}]}"#
    let transport = StubHTTPTransport([
      .stream(chunks: Fixtures.chunk(Data(toolRoundSSE.utf8), mode: .splitUTF8AndCRLF)),
      .json(body: unaryFinal),
    ])
    let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: transport)
    let model = OpenAIChatCompletionsModel.openRouter(
      id: "google/gemini-2.5-pro",
      endpoint: endpoint,
    )

    let session = LanguageModelSession(model: model, tools: [OpenRouterPriceTool()])
    let reply = try await session.respond(to: "Matcha price?")
    #expect(reply.content == "Matcha is 5.")

    try #require(transport.recordedRequests.count == 2)
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let assistant = try #require(
      req2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") }
    )
    let details = try #require(assistant["reasoning_details"]?.arrayValue)
    #expect(details.count == 3)
    #expect(details[0]["id"] == .string("g_signed"))
    #expect(details[0]["text"] == .string("Check price"))
    #expect(details[0]["signature"] == .string("sig-gem-ok"))
    #expect(details[1]["type"] == .string("reasoning.summary"))
    #expect(details[1]["summary"] == .string("Sum mary"))
    #expect(details[2]["type"] == .string("reasoning.encrypted"))
    #expect(details[2]["data"] == .string("AAABBB"))
  }

  @Test("Chat Completions stamps served model into Canonical Origin so mismatched signatures are never replayed")
  func chatServedModelCanonicalOriginIsolation() async throws {
    let mismatchedRound1SSE = """
      data: {"model":"openai/gpt-5.2","provider":"OpenAI","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","index":0,"id":"r_gpt","format":"openai-responses-v1","text":"GPT thought","signature":"sig-gpt-only"}]},"finish_reason":null}]}

      data: {"model":"openai/gpt-5.2","provider":"OpenAI","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_m1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"tea\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let round2FinalSSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Tea is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(mismatchedRound1SSE.utf8)]),
      .stream(chunks: [Data(round2FinalSSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: transport)
    let requestedClaude = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: endpoint,
    )
    let session = LanguageModelSession(model: requestedClaude, tools: [OpenRouterPriceTool()])
    let reply = try await session.respond(to: "Tea price?")
    #expect(reply.content == "Tea is 5.")

    // Round 2 targets anthropic/claude-sonnet-4 while Round 1 was served by openai/gpt-5.2:
    // signatures MUST NOT replay, while paired tool call + tool result MUST stay intact.
    try #require(transport.recordedRequests.count == 2)
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let messages = try #require(req2["messages"]?.arrayValue)
    let assistant = try #require(messages.first { $0["role"] == .string("assistant") })
    #expect(assistant["reasoning_details"] == nil)
    #expect(assistant["reasoning"] == nil)
    #expect(assistant["tool_calls"]?[0]?["id"] == .string("call_m1"))
    #expect(messages.contains { $0["role"] == .string("tool") && $0["tool_call_id"] == .string("call_m1") })

    // Replaying the same transcript on a model pinned to the actual served model (openai/gpt-5.2)
    // matches the stamped Canonical Origin, whereas a third model (google/gemini-2.5-pro) does not.
    let sameServedTransport = StubHTTPTransport([
      .json(body: #"{"choices":[{"message":{"content":"GPT ok"},"finish_reason":"stop"}]}"#)
    ])
    let sameServedModel = OpenAIChatCompletionsModel.openRouter(
      id: "openai/gpt-5.2",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: sameServedTransport),
      openRouter: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    _ = try await LanguageModelSession(
      model: sameServedModel,
      tools: [OpenRouterPriceTool()],
      transcript: session.transcript,
    ).respond(to: "Continue")
    let sameServedReq = try TestJSON.parse(try #require(sameServedTransport.recordedRequests[0].body))
    let sameServedAssistant = try #require(
      sameServedReq["messages"]?.arrayValue?.first {
        $0["role"] == .string("assistant") && $0["tool_calls"] != nil
      }
    )
    #expect(sameServedAssistant["reasoning_details"]?[0]?["signature"] == .string("sig-gpt-only"))

    let thirdTransport = StubHTTPTransport([
      .json(body: #"{"choices":[{"message":{"content":"Gem ok"},"finish_reason":"stop"}]}"#)
    ])
    let thirdModel = OpenAIChatCompletionsModel.openRouter(
      id: "google/gemini-2.5-pro",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: thirdTransport),
      openRouter: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    _ = try await LanguageModelSession(
      model: thirdModel,
      tools: [OpenRouterPriceTool()],
      transcript: session.transcript,
    ).respond(to: "Continue")
    let thirdReq = try TestJSON.parse(try #require(thirdTransport.recordedRequests[0].body))
    for msg in try #require(thirdReq["messages"]?.arrayValue) where msg["role"] == .string("assistant") {
      #expect(msg["reasoning_details"] == nil)
    }
  }

  @Test(
    "Responses stamps served model into Canonical Origin, isolating mismatched reasoning while replaying same-model reasoning"
  )
  func responsesServedModelCanonicalOriginIsolation() async throws {
    let mismatchedSSE = """
      event: response.created
      data: {"type":"response.created","response":{"id":"resp_m1","status":"in_progress","model":"openai/gpt-5.2"}}

      event: response.reasoning_summary_text.delta
      data: {"type":"response.reasoning_summary_text.delta","output_index":0,"item_id":"rs_1","delta":"GPT plan"}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"GPT plan"}],"encrypted_content":"enc_gpt_only"}}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_r1","name":"lookup_price","arguments":"{\\"item\\":\\"cocoa\\"}"}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_m1","status":"completed","model":"openai/gpt-5.2","output":[{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"GPT plan"}],"encrypted_content":"enc_gpt_only"},{"type":"function_call","id":"fc_1","call_id":"call_r1","name":"lookup_price","arguments":"{\\"item\\":\\"cocoa\\"}"}],"usage":{"input_tokens":10,"output_tokens":8,"total_tokens":18}}}

      """
    let completedFinalSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_m2","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"message","id":"msg_2","role":"assistant","content":[{"type":"output_text","text":"Cocoa is 5."}]}],"usage":{"input_tokens":12,"output_tokens":4,"total_tokens":16}}}

      """

    let mismatchTransport = StubHTTPTransport([
      .stream(chunks: Fixtures.chunk(Data(mismatchedSSE.utf8), mode: .splitUTF8AndCRLF)),
      .stream(chunks: [Data(completedFinalSSE.utf8)]),
    ])
    let mismatchModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: mismatchTransport),
    )
    let mismatchReply = try await LanguageModelSession(model: mismatchModel, tools: [OpenRouterPriceTool()])
      .respond(to: "Cocoa price?")
    #expect(mismatchReply.content == "Cocoa is 5.")

    try #require(mismatchTransport.recordedRequests.count == 2)
    let mismatchReq2 = try TestJSON.parse(try #require(mismatchTransport.recordedRequests[1].body))
    let mismatchInput = try #require(mismatchReq2["input"]?.arrayValue)
    #expect(!mismatchInput.contains { $0["type"] == .string("reasoning") })
    #expect(mismatchInput.contains { $0["type"] == .string("function_call") && $0["call_id"] == .string("call_r1") })
    #expect(
      mismatchInput.contains { $0["type"] == .string("function_call_output") && $0["call_id"] == .string("call_r1") }
    )

    // Same served model DOES replay encrypted reasoning item.
    let sameModelSSE = mismatchedSSE.replacingOccurrences(of: "openai/gpt-5.2", with: "anthropic/claude-sonnet-4")
    let sameTransport = StubHTTPTransport([
      .stream(chunks: [Data(sameModelSSE.utf8)]),
      .stream(chunks: [Data(completedFinalSSE.utf8)]),
    ])
    let sameModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: sameTransport),
    )
    let sameReply = try await LanguageModelSession(model: sameModel, tools: [OpenRouterPriceTool()])
      .respond(to: "Cocoa price?")
    #expect(sameReply.content == "Cocoa is 5.")

    let sameReq2 = try TestJSON.parse(try #require(sameTransport.recordedRequests[1].body))
    let sameInput = try #require(sameReq2["input"]?.arrayValue)
    let replayedReasoning = try #require(sameInput.first { $0["type"] == .string("reasoning") })
    #expect(replayedReasoning["encrypted_content"] == .string("enc_gpt_only"))
  }

  @Test(
    "Chat Completions disables opaque reasoning replay by default for fallbacks and dynamic routers while preserving text, tools, and media",
    arguments: [
      (
        "anthropic/claude-sonnet-4", OpenRouterOptions(models: ["anthropic/claude-sonnet-4", "openai/gpt-5.2"]),
        "anthropic/claude-sonnet-4",
      ),
      ("anthropic/claude-sonnet-4", OpenRouterOptions(fallbacks: ["openai/gpt-5.2"]), "anthropic/claude-sonnet-4"),
      (OpenRouterRouter.auto.modelID, OpenRouterOptions.default, "anthropic/claude-sonnet-4"),
      (OpenRouterRouter.auto.modelID, OpenRouterOptions.default, OpenRouterRouter.auto.modelID),
      (OpenRouterRouter.free.with(.nitro), OpenRouterOptions.default, "meta-llama/llama-3.3-70b-instruct:free"),
    ],
  )
  func chatFallbackAndDynamicRouterSuppressOpaqueReasoning(
    modelID: String,
    openRouter: OpenRouterOptions,
    servedModel: String,
  ) async throws {
    let round1SSE = """
      data: {"model":"\(servedModel)","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","index":0,"id":"r_sig","format":"anthropic-claude-v1","text":"Secret thought","signature":"sig-fallback-test"}],"content":"Checking price..."},"finish_reason":null}]}

      data: {"model":"\(servedModel)","provider":"Anthropic","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_fb_1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"latte\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let round2SSE = """
      data: {"model":"\(servedModel)","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.encrypted","index":0,"id":"r_enc","data":"enc-blob"}],"content":"Latte is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let turn2SSE = """
      data: {"model":"\(servedModel)","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"You're welcome!"},"finish_reason":"stop"}]}

      data: [DONE]

      """

    let transport = StubHTTPTransport([
      .stream(chunks: [Data(round1SSE.utf8)]),
      .stream(chunks: [Data(round2SSE.utf8)]),
      .stream(chunks: [Data(turn2SSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: transport)
    let model = OpenAIChatCompletionsModel.openRouter(
      id: modelID,
      endpoint: endpoint,
      openRouter: openRouter,
    )
    let image = try makeTestImage()
    let session = LanguageModelSession(model: model, tools: [OpenRouterPriceTool()])
    let turn1 = try await session.respond(
      to: Prompt {
        "Check latte price in this photo"
        Attachment(image)
      }
    )
    #expect(turn1.content == "Latte is 5.")

    let turn2 = try await session.respond(to: "Thanks!")
    #expect(turn2.content == "You're welcome!")

    try #require(transport.recordedRequests.count == 3)
    for requestIndex in [1, 2] {
      let body = try TestJSON.parse(try #require(transport.recordedRequests[requestIndex].body))
      let messages = try #require(body["messages"]?.arrayValue)
      for msg in messages where msg["role"] == .string("assistant") {
        #expect(msg["reasoning_details"] == nil)
        #expect(msg["reasoning"] == nil)
        #expect(msg["reasoning_content"] == nil)
      }
      let userParts = try #require(messages.first { $0["role"] == .string("user") }?["content"]?.arrayValue)
      #expect(userParts.contains { $0["type"] == .string("image_url") })
      let toolAssistant = try #require(
        messages.first { $0["role"] == .string("assistant") && $0["tool_calls"]?[0]?["id"] == .string("call_fb_1") }
      )
      #expect(toolAssistant["content"] == .string("Checking price..."))
      #expect(messages.contains { $0["role"] == .string("tool") && $0["tool_call_id"] == .string("call_fb_1") })
    }
    let turn2Body = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    let turn2Messages = try #require(turn2Body["messages"]?.arrayValue)
    #expect(
      turn2Messages.contains {
        $0["role"] == .string("assistant") && $0["content"]?.stringValue?.contains("Latte is 5.") == true
      }
    )
  }

  @Test(
    "Responses disables opaque reasoning replay by default for fallbacks and dynamic routers while preserving text, tools, and media",
    arguments: [
      (
        "anthropic/claude-sonnet-4", OpenRouterOptions(models: ["anthropic/claude-sonnet-4", "openai/gpt-5.2"]),
        "anthropic/claude-sonnet-4",
      ),
      ("anthropic/claude-sonnet-4", OpenRouterOptions(fallbacks: ["openai/gpt-5.2"]), "anthropic/claude-sonnet-4"),
      (OpenRouterRouter.auto.with(.exacto), OpenRouterOptions.default, "anthropic/claude-sonnet-4"),
      (OpenRouterRouter.free.modelID, OpenRouterOptions.default, "meta-llama/llama-3.3-70b-instruct:free"),
    ],
  )
  func responsesFallbackAndDynamicRouterSuppressOpaqueReasoning(
    modelID: String,
    openRouter: OpenRouterOptions,
    servedModel: String,
  ) async throws {
    let round1SSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_fb_1","status":"completed","model":"\(servedModel)","output":[{"type":"reasoning","id":"rs_fb","summary":[{"type":"summary_text","text":"Plan"}],"encrypted_content":"enc_fb_secret"},{"type":"message","id":"msg_fb_1","role":"assistant","content":[{"type":"output_text","text":"Checking menu"}]},{"type":"function_call","id":"fc_fb_1","call_id":"call_rfb_1","name":"lookup_price","arguments":"{\\"item\\":\\"mocha\\"}"}],"usage":{"input_tokens":15,"output_tokens":10,"total_tokens":25}}}

      """
    let round2SSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_fb_2","status":"completed","model":"\(servedModel)","output":[{"type":"reasoning","id":"rs_fb_2","summary":[{"type":"summary_text","text":"Done"}],"encrypted_content":"enc_fb_2"},{"type":"message","id":"msg_fb_2","role":"assistant","content":[{"type":"output_text","text":"Mocha is 5."}]}],"usage":{"input_tokens":18,"output_tokens":6,"total_tokens":24}}}

      """
    let turn2SSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_fb_3","status":"completed","model":"\(servedModel)","output":[{"type":"message","id":"msg_fb_3","role":"assistant","content":[{"type":"output_text","text":"Anytime!"}]}],"usage":{"input_tokens":20,"output_tokens":3,"total_tokens":23}}}

      """

    let transport = StubHTTPTransport([
      .stream(chunks: [Data(round1SSE.utf8)]),
      .stream(chunks: [Data(round2SSE.utf8)]),
      .stream(chunks: [Data(turn2SSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: transport)
    let model = OpenAIResponsesModel.openRouter(
      id: modelID,
      endpoint: endpoint,
      options: .init(reasoningScope: .allTurns),
      openRouter: openRouter,
    )
    let image = try makeTestImage()
    let session = LanguageModelSession(model: model, tools: [OpenRouterPriceTool()])
    let turn1 = try await session.respond(
      to: Prompt {
        "Check mocha price"
        Attachment(image)
      }
    )
    #expect(turn1.content.contains("Mocha is 5."))

    let turn2 = try await session.respond(to: "Thanks!")
    #expect(turn2.content == "Anytime!")

    try #require(transport.recordedRequests.count == 3)
    for requestIndex in [1, 2] {
      let body = try TestJSON.parse(try #require(transport.recordedRequests[requestIndex].body))
      let input = try #require(body["input"]?.arrayValue)
      #expect(!input.contains { $0["type"] == .string("reasoning") })
      let firstUser = try #require(input.first { $0["type"] == .string("message") && $0["role"] == .string("user") })
      let userParts = try #require(firstUser["content"]?.arrayValue)
      #expect(userParts.contains { $0["type"] == .string("input_image") })
      #expect(input.contains { $0["type"] == .string("function_call") && $0["call_id"] == .string("call_rfb_1") })
      #expect(
        input.contains { $0["type"] == .string("function_call_output") && $0["call_id"] == .string("call_rfb_1") })
    }
    let turn2Body = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    let turn2Input = try #require(turn2Body["input"]?.arrayValue)
    #expect(
      turn2Input.contains { item in
        item["type"] == .string("message") && item["role"] == .string("assistant")
          && (item["content"]?.arrayValue?.contains { $0["text"]?.stringValue?.contains("Mocha is 5.") == true }
            == true)
      }
    )
  }

  @Test(
    "Explicit OpenRouter reasoningReplay policies control replay scope and dynamic router transcript transfer isolates served origin"
  )
  func explicitReasoningReplayPoliciesAndRouterTranscriptTransfer() async throws {
    let round1SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","index":0,"id":"r_signed","format":"anthropic-claude-v1","text":"Analyze","signature":"sig-claude-1"}]},"finish_reason":null}]}

      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_p1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"chai\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let round2SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Chai is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """

    // 1. Explicit `.disabled` suppresses replay even on a pinned model's active tool round.
    let disabledTransport = StubHTTPTransport([
      .stream(chunks: [Data(round1SSE.utf8)]),
      .stream(chunks: [Data(round2SSE.utf8)]),
    ])
    let disabledModel = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: disabledTransport),
      openRouter: .init(reasoningReplay: .disabled),
    )
    _ = try await LanguageModelSession(model: disabledModel, tools: [OpenRouterPriceTool()]).respond(to: "Chai?")
    let disabledReq2 = try TestJSON.parse(try #require(disabledTransport.recordedRequests[1].body))
    let disabledAssistant = try #require(
      disabledReq2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") }
    )
    #expect(disabledAssistant["reasoning_details"] == nil)

    // 2. Transcript produced by `openrouter/auto` (served by `anthropic/claude-sonnet-4`) stamps
    //    `anthropic/claude-sonnet-4` as Canonical Origin: never replayed to `openai/gpt-5.2`.
    let routerTransport = StubHTTPTransport([
      .stream(chunks: [Data(round1SSE.utf8)]),
      .stream(chunks: [Data(round2SSE.utf8)]),
    ])
    let routerModel = OpenAIChatCompletionsModel.openRouter(
      id: OpenRouterRouter.auto.modelID,
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: routerTransport),
    )
    let routerSession = LanguageModelSession(model: routerModel, tools: [OpenRouterPriceTool()])
    _ = try await routerSession.respond(to: "Chai?")

    let foreignTransport = StubHTTPTransport([.stream(chunks: [Data(round2SSE.utf8)])])
    let foreignModel = OpenAIChatCompletionsModel.openRouter(
      id: "openai/gpt-5.2",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: foreignTransport),
      openRouter: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    _ = try await LanguageModelSession(
      model: foreignModel,
      tools: [OpenRouterPriceTool()],
      transcript: routerSession.transcript,
    ).respond(to: "Follow up")
    let foreignReq = try TestJSON.parse(try #require(foreignTransport.recordedRequests[0].body))
    for msg in try #require(foreignReq["messages"]?.arrayValue) where msg["role"] == .string("assistant") {
      #expect(msg["reasoning_details"] == nil)
    }

    // 3. Pinned Responses preserves signature-only reasoning items (without encrypted_content) on same origin.
    let signedOnlyResponsesSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_sig_1","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"reasoning","id":"rs_sig","summary":[{"type":"summary_text","text":"Signed thought"}],"signature":"sig_responses_claude"},{"type":"function_call","id":"fc_sig","call_id":"call_sig_1","name":"lookup_price","arguments":"{\\"item\\":\\"chai\\"}"}],"usage":{"input_tokens":10,"output_tokens":5,"total_tokens":15}}}

      """
    let signedFinalSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_sig_2","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"message","id":"msg_sig_2","role":"assistant","content":[{"type":"output_text","text":"Chai is 5."}]}],"usage":{"input_tokens":12,"output_tokens":4,"total_tokens":16}}}

      """
    let sigTransport = StubHTTPTransport([
      .stream(chunks: [Data(signedOnlyResponsesSSE.utf8)]),
      .stream(chunks: [Data(signedFinalSSE.utf8)]),
    ])
    let sigModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: sigTransport),
    )
    let sigReply = try await LanguageModelSession(model: sigModel, tools: [OpenRouterPriceTool()]).respond(to: "Chai?")
    #expect(sigReply.content == "Chai is 5.")

    let sigReq2 = try TestJSON.parse(try #require(sigTransport.recordedRequests[1].body))
    let sigInput = try #require(sigReq2["input"]?.arrayValue)
    let replayedSigned = try #require(sigInput.first { $0["type"] == .string("reasoning") })
    #expect(replayedSigned["signature"] == .string("sig_responses_claude"))
  }

  private func makeTestImage() throws -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = try #require(
      CGContext(
        data: nil,
        width: 4,
        height: 4,
        bitsPerComponent: 8,
        bytesPerRow: 16,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
      ))
    context.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1.0)
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    return try #require(context.makeImage())
  }
}
