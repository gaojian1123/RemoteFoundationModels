import CoreGraphics
import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Synchronization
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

  @Test(
    "Pinned routing variants (:exacto, :nitro, :floor, chained) preserve same-origin replay when OpenRouter strips the suffix, while isolating cross-model fallbacks"
  )
  func routingVariantsPreserveSameOriginReplayAndIsolateCrossModelFallback() async throws {
    // 1. Chat Completions: pinned `:exacto` where OpenRouter returns base `"model": "anthropic/claude-sonnet-4"`.
    let chatRound1SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","index":0,"id":"r_ex","format":"anthropic-claude-v1","text":"Exacto thought","signature":"sig-exacto-1"}]},"finish_reason":null}]}

      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_ex1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"espresso\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let chatRound2SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Espresso is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let chatTransport = StubHTTPTransport([
      .stream(chunks: [Data(chatRound1SSE.utf8)]),
      .stream(chunks: [Data(chatRound2SSE.utf8)]),
    ])
    let chatModel = OpenAIChatCompletionsModel.openRouter(
      id: OpenRouterModelID.applying(.exacto, to: "anthropic/claude-sonnet-4"),
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: chatTransport),
    )
    let chatReply = try await LanguageModelSession(model: chatModel, tools: [OpenRouterPriceTool()])
      .respond(to: "Espresso?")
    #expect(chatReply.content == "Espresso is 5.")

    let chatReq1 = try TestJSON.parse(try #require(chatTransport.recordedRequests[0].body))
    #expect(chatReq1["model"] == .string("anthropic/claude-sonnet-4:exacto"))
    let chatReq2 = try TestJSON.parse(try #require(chatTransport.recordedRequests[1].body))
    let chatAssistant = try #require(
      chatReq2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") }
    )
    let chatDetails = try #require(chatAssistant["reasoning_details"]?.arrayValue)
    #expect(chatDetails.count == 1)
    #expect(chatDetails[0]["signature"] == .string("sig-exacto-1"))

    // 2. Responses: pinned `:nitro` (and chained `:free:floor:nitro`) where OpenRouter strips the variant suffix.
    let respRound1SSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_v1","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"reasoning","id":"rs_v1","summary":[{"type":"summary_text","text":"Nitro plan"}],"encrypted_content":"enc_nitro_1"},{"type":"function_call","id":"fc_v1","call_id":"call_nv1","name":"lookup_price","arguments":"{\\"item\\":\\"latte\\"}"}],"usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16}}}

      """
    let respRound2SSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_v2","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"message","id":"msg_v2","role":"assistant","content":[{"type":"output_text","text":"Latte is 5."}]}],"usage":{"input_tokens":12,"output_tokens":4,"total_tokens":16}}}

      """
    let respTransport = StubHTTPTransport([
      .stream(chunks: [Data(respRound1SSE.utf8)]),
      .stream(chunks: [Data(respRound2SSE.utf8)]),
    ])
    let respModel = OpenAIResponsesModel.openRouter(
      id: OpenRouterModelID.applying([.floor, .nitro], to: "anthropic/claude-sonnet-4"),
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: respTransport),
    )
    let respReply = try await LanguageModelSession(model: respModel, tools: [OpenRouterPriceTool()])
      .respond(to: "Latte?")
    #expect(respReply.content == "Latte is 5.")

    let respReq1 = try TestJSON.parse(try #require(respTransport.recordedRequests[0].body))
    #expect(respReq1["model"] == .string("anthropic/claude-sonnet-4:floor:nitro"))
    let respReq2 = try TestJSON.parse(try #require(respTransport.recordedRequests[1].body))
    let respInputs = try #require(respReq2["input"]?.arrayValue)
    let replayedRespReasoning = try #require(respInputs.first { $0["type"] == .string("reasoning") })
    #expect(replayedRespReasoning["encrypted_content"] == .string("enc_nitro_1"))

    // 3. Non-trailing routing variant (`:nitro:free`) still matches served `:free` model on same-origin replay.
    let nonTrailingSSE = chatRound1SSE.replacingOccurrences(
      of: "anthropic/claude-sonnet-4", with: "meta-llama/llama-3.3-70b-instruct:free",
    )
    let nonTrailingTransport = StubHTTPTransport([
      .stream(chunks: [Data(nonTrailingSSE.utf8)]),
      .stream(chunks: [Data(chatRound2SSE.utf8)]),
    ])
    let nonTrailingModel = OpenAIChatCompletionsModel.openRouter(
      id: "meta-llama/llama-3.3-70b-instruct:nitro:free",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: nonTrailingTransport),
    )
    _ = try await LanguageModelSession(model: nonTrailingModel, tools: [OpenRouterPriceTool()]).respond(
      to: "Espresso?"
    )
    let nonTrailingReq2 = try TestJSON.parse(try #require(nonTrailingTransport.recordedRequests[1].body))
    let nonTrailingAssistant = try #require(
      nonTrailingReq2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") }
    )
    let nonTrailingDetails = try #require(nonTrailingAssistant["reasoning_details"]?.arrayValue)
    #expect(nonTrailingDetails.count == 1)
    #expect(nonTrailingDetails[0]["signature"] == .string("sig-exacto-1"))

    // 4. Cross-model fallback on `:exacto` (requested Claude `:exacto`, served `openai/gpt-5`) MUST suppress replay.
    let crossChatSSE = chatRound1SSE.replacingOccurrences(of: "anthropic/claude-sonnet-4", with: "openai/gpt-5")
    let crossChatTransport = StubHTTPTransport([
      .stream(chunks: [Data(crossChatSSE.utf8)]),
      .stream(chunks: [Data(chatRound2SSE.utf8)]),
    ])
    let crossChatModel = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-sonnet-4:exacto",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: crossChatTransport),
    )
    _ = try await LanguageModelSession(model: crossChatModel, tools: [OpenRouterPriceTool()]).respond(to: "Espresso?")
    let crossChatReq2 = try TestJSON.parse(try #require(crossChatTransport.recordedRequests[1].body))
    let crossChatAssistant = try #require(
      crossChatReq2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") }
    )
    #expect(crossChatAssistant["reasoning_details"] == nil)

    let crossRespSSE = respRound1SSE.replacingOccurrences(of: "anthropic/claude-sonnet-4", with: "openai/gpt-5")
    let crossRespTransport = StubHTTPTransport([
      .stream(chunks: [Data(crossRespSSE.utf8)]),
      .stream(chunks: [Data(respRound2SSE.utf8)]),
    ])
    let crossRespModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4:exacto",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: crossRespTransport),
    )
    _ = try await LanguageModelSession(model: crossRespModel, tools: [OpenRouterPriceTool()]).respond(to: "Latte?")
    let crossRespReq2 = try TestJSON.parse(try #require(crossRespTransport.recordedRequests[1].body))
    let crossRespInputs = try #require(crossRespReq2["input"]?.arrayValue)
    #expect(!crossRespInputs.contains { $0["type"] == .string("reasoning") })
  }

  @Test(
    "OpenRouter Responses signed-only reasoning preserves interleaved wire order, prunes trailing dangling items, deduplicates, and delegates media validation to core"
  )
  func responsesSignedOnlyReasoningOrderPruningDedupAndValidation() async throws {
    // 1. Interleaved [message(0), signedOnlyReasoning(1), functionCall(2)] MUST replay in exact order.
    let interleavedRound1 = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_ord_1","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"message","id":"msg_0","role":"assistant","content":[{"type":"output_text","text":"Let me check."}]},{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"Middle thought"}],"signature":"sig_mid_1"},{"type":"function_call","id":"fc_2","call_id":"call_ord_2","name":"lookup_price","arguments":"{\\"item\\":\\"oat\\"}"}],"usage":{"input_tokens":10,"output_tokens":8,"total_tokens":18}}}

      """
    let finalRound = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_ord_2","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"message","id":"msg_final","role":"assistant","content":[{"type":"output_text","text":"Oat is 5."}]}],"usage":{"input_tokens":12,"output_tokens":4,"total_tokens":16}}}

      """
    let ordTransport = StubHTTPTransport([
      .stream(chunks: [Data(interleavedRound1.utf8)]),
      .stream(chunks: [Data(finalRound.utf8)]),
    ])
    let ordModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: ordTransport),
    )
    let ordReply = try await LanguageModelSession(model: ordModel, tools: [OpenRouterPriceTool()]).respond(to: "Oat?")
    #expect(ordReply.content.contains("Oat is 5."))

    let ordReq2 = try TestJSON.parse(try #require(ordTransport.recordedRequests[1].body))
    let ordInputs = try #require(ordReq2["input"]?.arrayValue)
    let assistantItems = ordInputs.filter {
      let type = $0["type"]?.stringValue
      let role = $0["role"]?.stringValue
      return (type == "message" && role == "assistant") || type == "reasoning" || type == "function_call"
    }
    #expect(assistantItems.map(\.["type"]) == [.string("message"), .string("reasoning"), .string("function_call")])
    #expect(assistantItems[1]["signature"] == .string("sig_mid_1"))

    // 2. Trailing dangling signed-only reasoning [message(0), signedOnlyReasoning(1)] MUST be pruned.
    let trailingDanglingTurn1 = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_dang_1","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"message","id":"msg_d0","role":"assistant","content":[{"type":"output_text","text":"Initial answer"}]},{"type":"reasoning","id":"rs_d1","summary":[{"type":"summary_text","text":"Trailing thought"}],"signature":"sig_trailing_1"}],"usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16}}}

      """
    let danglingTransport = StubHTTPTransport([
      .stream(chunks: [Data(trailingDanglingTurn1.utf8)]),
      .stream(chunks: [Data(finalRound.utf8)]),
    ])
    let danglingModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: danglingTransport),
      openRouter: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    let danglingSession = LanguageModelSession(model: danglingModel)
    _ = try await danglingSession.respond(to: "First")
    _ = try await danglingSession.respond(to: "Second")
    let danglingReq2 = try TestJSON.parse(try #require(danglingTransport.recordedRequests[1].body))
    let danglingInputs = try #require(danglingReq2["input"]?.arrayValue)
    #expect(!danglingInputs.contains { $0["type"] == .string("reasoning") })
    #expect(
      danglingInputs.contains {
        $0["type"] == .string("message") && $0["role"] == .string("assistant")
      })

    // 3. Reasoning item carrying BOTH encrypted_content and signature MUST NOT be duplicated.
    let dualSignedRound1 = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_dup_1","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"reasoning","id":"rs_dup","summary":[{"type":"summary_text","text":"Dual"}],"encrypted_content":"enc_dual","signature":"sig_dual"},{"type":"function_call","id":"fc_dup","call_id":"call_dup_1","name":"lookup_price","arguments":"{\\"item\\":\\"milk\\"}"}],"usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16}}}

      """
    let dupTransport = StubHTTPTransport([
      .stream(chunks: [Data(dualSignedRound1.utf8)]),
      .stream(chunks: [Data(finalRound.utf8)]),
    ])
    let dupModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: dupTransport),
    )
    _ = try await LanguageModelSession(model: dupModel, tools: [OpenRouterPriceTool()]).respond(to: "Milk?")
    let dupReq2 = try TestJSON.parse(try #require(dupTransport.recordedRequests[1].body))
    let dupReasonings = try #require(dupReq2["input"]?.arrayValue).filter { $0["type"] == .string("reasoning") }
    #expect(dupReasonings.count == 1)

    // 4. Signed-only reasoning containing disallowed media MUST delegate to core validateReplay
    //    (throwing unsupportedTranscriptContent before auth, while respecting allowsImageReplay).
    let imageReasoningTurn1 = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_img_1","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"reasoning","id":"rs_img","summary":[{"type":"summary_text","text":"Saw img"},{"type":"input_image","image_url":"data:image/png;base64,AAAA"}],"signature":"sig_img_1"},{"type":"message","id":"msg_img","role":"assistant","content":[{"type":"output_text","text":"Described"}]}],"usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16}}}

      """
    let imageCaptureTransport = StubHTTPTransport([
      .stream(chunks: [Data(imageReasoningTurn1.utf8)]),
      .stream(chunks: [Data(finalRound.utf8)]),
    ])
    let visionModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: imageCaptureTransport),
      support: .init(capabilities: [.vision, .reasoning]),
      openRouter: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    let visionSession = LanguageModelSession(model: visionModel)
    _ = try await visionSession.respond(to: "Turn 1")

    // With .vision enabled (allowsImageReplay == true), replaying input_image inside signed-only reasoning succeeds.
    _ = try await visionSession.respond(to: "Turn 2 with vision")
    let visionReq2 = try TestJSON.parse(try #require(imageCaptureTransport.recordedRequests[1].body))
    let visionInputs = try #require(visionReq2["input"]?.arrayValue)
    #expect(visionInputs.contains { $0["type"] == .string("reasoning") && $0["signature"] == .string("sig_img_1") })

    // Without .vision (allowsImageReplay == false), core validateReplay rejects it BEFORE authentication.
    let noVisionAuthCalls = Mutex<Int>(0)
    let noVisionTransport = StubHTTPTransport()
    let noVisionModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(
        authentication: .apiKey {
          noVisionAuthCalls.withLock { $0 += 1 }
          return "sk-never"
        },
        transport: noVisionTransport,
      ),
      support: .init(capabilities: [.reasoning]),
      openRouter: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    do {
      _ = try await LanguageModelSession(model: noVisionModel, transcript: visionSession.transcript)
        .respond(to: "Turn 2 without vision")
      Issue.record("Expected LanguageModelError.unsupportedTranscriptContent for input_image without .vision")
    } catch LanguageModelError.unsupportedTranscriptContent(let details) {
      #expect(details.unsupportedContent.count == 1)
    }
    #expect(noVisionAuthCalls.withLock { $0 } == 0)
    #expect(noVisionTransport.recordedRequests.isEmpty)

    // Disallowed input_file inside signed-only reasoning is ALWAYS rejected BEFORE authentication.
    let fileReasoningTurn1 = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_file_1","status":"completed","model":"anthropic/claude-sonnet-4","output":[{"type":"reasoning","id":"rs_file","summary":[{"type":"summary_text","text":"Saw pdf"},{"type":"input_file","filename":"a.pdf","file_data":"data:application/pdf;base64,AAAA"}],"signature":"sig_file_1"},{"type":"message","id":"msg_file","role":"assistant","content":[{"type":"output_text","text":"Read"}]}],"usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16}}}

      """
    let fileCaptureTransport = StubHTTPTransport([.stream(chunks: [Data(fileReasoningTurn1.utf8)])])
    let fileCaptureModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: fileCaptureTransport),
      support: .init(capabilities: [.vision, .reasoning], fileInputs: [.document(.pdf)]),
      openRouter: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    let fileSession = LanguageModelSession(model: fileCaptureModel)
    _ = try await fileSession.respond(to: "Turn 1")

    let fileAuthCalls = Mutex<Int>(0)
    let fileReplayTransport = StubHTTPTransport()
    let fileReplayModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(
        authentication: .apiKey {
          fileAuthCalls.withLock { $0 += 1 }
          return "sk-never"
        },
        transport: fileReplayTransport,
      ),
      support: .init(capabilities: [.vision, .reasoning], fileInputs: [.document(.pdf)]),
      openRouter: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    do {
      _ = try await LanguageModelSession(model: fileReplayModel, transcript: fileSession.transcript)
        .respond(to: "Turn 2")
      Issue.record("Expected LanguageModelError.unsupportedTranscriptContent for input_file in signed-only reasoning")
    } catch LanguageModelError.unsupportedTranscriptContent(let details) {
      #expect(details.unsupportedContent.count == 1)
    }
    #expect(fileAuthCalls.withLock { $0 } == 0)
    #expect(fileReplayTransport.recordedRequests.isEmpty)
  }

  @Test(
    "Chat Completions drops reasoning-only turns whose reasoning_details were all filtered out instead of emitting a ghost empty assistant message"
  )
  func chatDropsGhostAssistantMessageWhenAllReasoningDetailsFilteredOut() async throws {
    // Capture a real same-origin Transcript.Reasoning entry containing only unsigned reasoning_details
    // via Turn 1, then replay a reasoning-only assistant turn (e.g. after a pruned dangling tool call).
    let turn1SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","index":0,"id":"u_only","format":"anthropic-claude-v1","text":"Unsigned thought only"}],"content":"Done."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let turn2SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Ready."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(turn1SSE.utf8)]),
      .stream(chunks: [Data(turn2SSE.utf8)]),
    ])
    let model = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: transport),
      openRouter: .init(reasoningReplay: .replay(scope: .allTurns)),
    )
    let session = LanguageModelSession(model: model)
    _ = try await session.respond(to: "First")

    let promptEntry = try #require(
      session.transcript.first {
        if case .prompt = $0 { return true }
        return false
      }
    )
    let reasoningEntry = try #require(
      session.transcript.first {
        if case .reasoning = $0 { return true }
        return false
      }
    )
    let reasoningOnlyTranscript = Transcript(entries: [promptEntry, reasoningEntry])
    let resumedSession = LanguageModelSession(model: model, transcript: reasoningOnlyTranscript)
    let reply = try await resumedSession.respond(to: "Second")
    #expect(reply.content == "Ready.")

    try #require(transport.recordedRequests.count == 2)
    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let messages = try #require(req2["messages"]?.arrayValue)
    #expect(!messages.contains { $0["role"] == .string("assistant") })
    #expect(messages.map(\.["role"]) == [.string("user"), .string("user")])
  }

  @Test("OpenRouter reasoning_details promotes an initial id:null chunk when a later chunk supplies the block id")
  func lateIDPromotionMergesIntoSingleReasoningDetailsBlock() async throws {
    let round1SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","index":0,"id":null,"format":"anthropic-claude-v1","text":"Step 1. "}]},"finish_reason":null}]}

      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","index":0,"id":"r_late","format":"anthropic-claude-v1","text":"Step 2.","signature":"sig-late-id"}],"tool_calls":[{"index":0,"id":"call_late","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"matcha\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let round2SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Matcha is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(round1SSE.utf8)]),
      .stream(chunks: [Data(round2SSE.utf8)]),
    ])
    let model = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: transport),
    )
    let reply = try await LanguageModelSession(model: model, tools: [OpenRouterPriceTool()]).respond(to: "Matcha?")
    #expect(reply.content == "Matcha is 5.")

    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let assistant = try #require(req2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    let details = try #require(assistant["reasoning_details"]?.arrayValue)
    try #require(details.count == 1)
    #expect(details[0]["id"] == .string("r_late"))
    #expect(details[0]["text"] == .string("Step 1. Step 2."))
    #expect(details[0]["signature"] == .string("sig-late-id"))
  }

  @Test("OpenRouter reasoning_details matches omitted-index continuation chunks by (type, id)")
  func omittedIndexContinuationMatchesByTypeAndID() async throws {
    let round1SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","id":"r_first","format":"anthropic-claude-v1","text":"First.","signature":"sig-first"},{"type":"reasoning.text","id":"r_second","format":"anthropic-claude-v1","text":"Second part 1. "}]},"finish_reason":null}]}

      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.text","id":"r_second","format":"anthropic-claude-v1","text":"Second part 2.","signature":"sig-second"}],"tool_calls":[{"index":0,"id":"call_omitted","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"chai\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let round2SSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Chai is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(round1SSE.utf8)]),
      .stream(chunks: [Data(round2SSE.utf8)]),
    ])
    let model = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: transport),
    )
    let reply = try await LanguageModelSession(model: model, tools: [OpenRouterPriceTool()]).respond(to: "Chai?")
    #expect(reply.content == "Chai is 5.")

    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let assistant = try #require(req2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    let details = try #require(assistant["reasoning_details"]?.arrayValue)
    try #require(details.count == 2)
    #expect(details[0]["id"] == .string("r_first"))
    #expect(details[0]["text"] == .string("First."))
    #expect(details[1]["id"] == .string("r_second"))
    #expect(details[1]["text"] == .string("Second part 1. Second part 2."))
    #expect(details[1]["signature"] == .string("sig-second"))
  }

  @Test(
    "OpenRouter deduplicates reasoning metadata when reasoning_details arrives alongside plain reasoning and falls back to plain reasoning_content"
  )
  func openRouterDeduplicatesReasoningDetailsAndFallsBackToPlainReasoningContent() async throws {
    // 1. Both `reasoning` and `reasoning_details` arrive -> persist only `rfm.reasoning_details_json` (no duplicate copies, no doubled UI text).
    let mixedRound1 = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"reasoning":"Mixed thought","reasoning_details":[{"type":"reasoning.text","index":0,"id":"r_mix","format":"anthropic-claude-v1","text":"Mixed thought","signature":"sig-mix"}],"tool_calls":[{"index":0,"id":"call_mix","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"mocha\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let mixedRound2 = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Mocha is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let mixedTransport = StubHTTPTransport([
      .stream(chunks: [Data(mixedRound1.utf8)]),
      .stream(chunks: [Data(mixedRound2.utf8)]),
    ])
    let mixedModel = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: mixedTransport),
    )
    let mixedSession = LanguageModelSession(model: mixedModel, tools: [OpenRouterPriceTool()])
    let mixedReply = try await mixedSession.respond(to: "Mocha?")
    #expect(mixedReply.content == "Mocha is 5.")

    let reasoningEntry = try #require(
      mixedSession.transcript.compactMap { entry -> Transcript.Reasoning? in
        guard case .reasoning(let reasoning) = entry else { return nil }
        return reasoning
      }.first
    )
    let visibleText = reasoningEntry.segments.compactMap { segment -> String? in
      if case .text(let part) = segment { return part.content }
      return nil
    }.joined()
    #expect(visibleText == "Mixed thought")
    #expect(reasoningEntry.metadata["rfm.reasoning_details_json"] != nil)
    #expect(reasoningEntry.metadata["rfm.reasoning_text"] == nil)
    #expect(reasoningEntry.metadata["rfm.reasoning_content"] == nil)

    // 2. Plain `reasoning_content` without `reasoning_details` falls back cleanly and replays on the next tool round.
    let plainRound1 = """
      data: {"model":"deepseek/deepseek-r1","provider":"DeepSeek","choices":[{"index":0,"delta":{"reasoning_content":"Plain RC thought","tool_calls":[{"index":0,"id":"call_rc","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"tea\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let plainRound2 = """
      data: {"model":"deepseek/deepseek-r1","provider":"DeepSeek","choices":[{"index":0,"delta":{"content":"Tea is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let plainTransport = StubHTTPTransport([
      .stream(chunks: [Data(plainRound1.utf8)]),
      .stream(chunks: [Data(plainRound2.utf8)]),
    ])
    let plainModel = OpenAIChatCompletionsModel.openRouter(
      id: "deepseek/deepseek-r1",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: plainTransport),
    )
    let plainReply = try await LanguageModelSession(model: plainModel, tools: [OpenRouterPriceTool()]).respond(
      to: "Tea?"
    )
    #expect(plainReply.content == "Tea is 5.")

    let plainReq2 = try TestJSON.parse(try #require(plainTransport.recordedRequests[1].body))
    let plainAssistant = try #require(plainReq2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(plainAssistant["reasoning_content"] == .string("Plain RC thought"))
    #expect(plainAssistant["reasoning_details"] == nil)

    // 3. `reasoning.summary` carrying empty `"text": ""` falls back to `"summary"` for visible reasoning.
    let emptyTextSummarySSE = """
      data: {"model":"google/gemini-2.5-pro","provider":"Google","choices":[{"index":0,"delta":{"reasoning_details":[{"type":"reasoning.summary","index":0,"id":"r_sum_empty","text":"","summary":"Summary fallback"}],"content":"Done."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let summaryTransport = StubHTTPTransport([.stream(chunks: [Data(emptyTextSummarySSE.utf8)])])
    let summaryModel = OpenAIChatCompletionsModel.openRouter(
      id: "google/gemini-2.5-pro",
      endpoint: RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: summaryTransport),
    )
    let summarySession = LanguageModelSession(model: summaryModel)
    _ = try await summarySession.respond(to: "Summarize")
    let summaryText = summarySession.transcript.compactMap { entry -> String? in
      guard case .reasoning(let reasoning) = entry else { return nil }
      return reasoning.segments.compactMap { segment -> String? in
        if case .text(let part) = segment { return part.content }
        return nil
      }.joined()
    }.joined()
    #expect(summaryText == "Summary fallback")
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
