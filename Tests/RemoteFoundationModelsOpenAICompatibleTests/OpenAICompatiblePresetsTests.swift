import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

private struct PresetPriceTool: Tool {
  let name = "lookup_price"
  let description = "Look up item price."
  var onCall: (@Sendable () -> Void)? = nil

  @Generable
  struct Arguments {
    @Guide(description: "Item name")
    var item: String
  }

  func call(arguments: Arguments) async throws -> String {
    onCall?()
    return "{\"item\":\"\(arguments.item)\",\"price\":5}"
  }
}

@Suite("OpenAICompatible DeepSeek, Ollama, and vLLM presets")
struct OpenAICompatiblePresetsTests {
  @Test("DeepSeek preset uses api.deepseek.com, max_tokens, and all-turn reasoning_content replay with full overrides")
  func deepSeekPresetAndOverrides() async throws {
    let toolRoundSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning_content":"Check menu price"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_ds_1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"espresso\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let turn1FinalSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning_content":"Price is 5"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"content":"Espresso is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let turn2SSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Anything else?"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"deepseek-reasoner","owned_by":"deepseek"}]}"#),
      .stream(chunks: [Data(toolRoundSSE.utf8)]),
      .stream(chunks: [Data(turn1FinalSSE.utf8)]),
      .stream(chunks: [Data(turn2SSE.utf8)]),
    ])

    let endpoint = RemoteEndpoint.deepSeek(authentication: .apiKey("sk-deepseek"), transport: transport)
    #expect(endpoint.baseURL == RemoteEndpoint.deepSeekBaseURL)
    #expect(endpoint.baseURL.absoluteString == "https://api.deepseek.com")

    let discovered = try await endpoint.listModels(retryPolicy: .disabled)
    #expect(discovered.map(\.id) == ["deepseek-reasoner"])

    let model = endpoint.chatModel(id: "deepseek-flash")
    #expect(model.baseURL == RemoteEndpoint.deepSeekBaseURL)
    #expect(model.endpointURL.absoluteString == "https://api.deepseek.com/chat/completions")
    #expect(model.options == .deepSeek)
    #expect(model.options.structuredOutput == .jsonObject)
    #expect(model.options.tools.schema.strict == false)
    #expect(model.compatibleOptions == .deepSeek)
    #expect(model.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(model.compatibleOptions?.reasoningReplay == .replay(scope: .allTurns, dialect: .reasoningContent))

    let session = LanguageModelSession(model: model, tools: [PresetPriceTool()])
    let turn1 = try await session.respond(
      to: "How much is espresso?",
      options: GenerationOptions(maximumResponseTokens: 512),
    )
    #expect(turn1.content == "Espresso is 5.")

    let turn2 = try await session.respond(to: "Great, thanks!")
    #expect(turn2.content == "Anything else?")

    try #require(transport.recordedRequests.count == 4)
    #expect(transport.recordedRequests[0].url.absoluteString == "https://api.deepseek.com/models")
    #expect(transport.recordedRequests[0].headers["Authorization"] == "Bearer sk-deepseek")
    #expect(transport.recordedRequests[1].url.absoluteString == "https://api.deepseek.com/chat/completions")

    let req1Body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(req1Body["max_tokens"] == .integer(512))
    #expect(req1Body["max_completion_tokens"] == nil)
    #expect(req1Body["stream_options"]?["include_usage"] == .bool(true))
    // Default DeepSeek Chat options omit Beta `strict: true` on tool definitions.
    let firstTool = try #require(req1Body["tools"]?.arrayValue?.first)
    #expect(firstTool["function"]?["strict"] == nil)

    // Default DeepSeek Chat structured output uses `json_object` (not `json_schema`) with local validation.
    let structuredTransport = StubHTTPTransport([
      .json(
        body: #"{"choices":[{"message":{"role":"assistant","content":"{\"item\":\"mocha\"}"},"finish_reason":"stop"}]}"#
      )
    ])
    let structuredModel = RemoteEndpoint.deepSeek(
      authentication: .apiKey("sk-deepseek"),
      transport: structuredTransport,
    ).chatModel(id: "deepseek-flash")
    let structuredReply = try await LanguageModelSession(model: structuredModel).respond(
      to: "Name one coffee item.",
      generating: PresetPriceTool.Arguments.self,
    )
    #expect(structuredReply.content.item == "mocha")
    let structuredReqBody = try TestJSON.parse(try #require(structuredTransport.recordedRequests.first?.body))
    #expect(structuredReqBody["response_format"]?["type"] == .string("json_object"))
    #expect(structuredReqBody["response_format"]?["json_schema"] == nil)

    // Tool-loop sub-round replays reasoning_content.
    let req2Body = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    let req2Assistant = try #require(req2Body["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(req2Assistant["reasoning_content"] == .string("Check menu price"))

    // Subsequent user turn ALSO replays prior-turn reasoning_content under DeepSeek's all-turns default.
    let req3Body = try TestJSON.parse(try #require(transport.recordedRequests[3].body))
    let req3Assistants = try #require(req3Body["messages"]?.arrayValue).filter { $0["role"] == .string("assistant") }
    #expect(req3Assistants.count == 2)
    #expect(req3Assistants[0]["reasoning_content"] == .string("Check menu price"))
    #expect(req3Assistants[1]["reasoning_content"] == .string("Price is 5"))

    // Callers can override both endpoint (e.g. /v1 proxy) and any CompatibleOptions field, and use Responses API.
    let overrideTransport = StubHTTPTransport([
      .stream(chunks: [Data(turn2SSE.utf8)]),
      .stream(
        chunks: [
          Data(
            """
            event: response.completed
            data: {"type":"response.completed","response":{"id":"resp_ds","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"DeepSeek responses"}]}]}}

            """.utf8)
        ]),
    ])
    let proxyEndpoint = try RemoteEndpoint.deepSeek(
      baseURL: try #require(URL(string: "https://proxy.example.test/deepseek/v1")),
      authentication: .apiKey("sk-proxy"),
      transport: overrideTransport,
    )
    let overriddenChat = proxyEndpoint.chatModel(id: "deepseek-chat") {
      $0.compatible.usesLegacyMaxTokens = false
      $0.compatible.includesStreamUsage = false
      $0.compatible.reasoningReplay = .disabled
    }
    #expect(overriddenChat.baseURL == proxyEndpoint.baseURL)
    #expect(overriddenChat.compatibleOptions?.usesLegacyMaxTokens == false)
    #expect(overriddenChat.compatibleOptions?.reasoningReplay == .disabled)
    _ = try await LanguageModelSession(model: overriddenChat).respond(
      to: "Hello",
      options: GenerationOptions(maximumResponseTokens: 128),
    )
    let overrideBody = try TestJSON.parse(try #require(overrideTransport.recordedRequests[0].body))
    #expect(
      overrideTransport.recordedRequests[0].url.absoluteString
        == "https://proxy.example.test/deepseek/v1/chat/completions")
    #expect(overrideBody["max_completion_tokens"] == .integer(128))
    #expect(overrideBody["max_tokens"] == nil)
    #expect(overrideBody["stream_options"] == nil)

    let dsResponses = RemoteEndpoint.deepSeek(
      authentication: .apiKey("sk-deepseek"),
      transport: overrideTransport,
    ).responsesModel(id: "deepseek-flash")
    #expect(dsResponses.baseURL == RemoteEndpoint.deepSeekBaseURL)
    #expect(dsResponses.endpointURL.absoluteString == "https://api.deepseek.com/responses")
    #expect(dsResponses.options == .deepSeek)
    #expect(dsResponses.options.tools.schema.strict == false)
    #expect(dsResponses.compatibleOptions == .deepSeek)
    #expect(dsResponses.options.reasoningScope == .allTurns)
    let dsResponsesReply = try await LanguageModelSession(model: dsResponses).respond(to: "Hello")
    #expect(dsResponsesReply.content == "DeepSeek responses")

    // DeepSeek Responses thinking mode: unsigned reasoning_text items replay across tool loops and turns.
    let dsRespToolRound1 = """
      event: response.reasoning_text.delta
      data: {"type":"response.reasoning_text.delta","output_index":0,"item_id":"rs_ds_1","delta":"Check "}

      event: response.reasoning_text.delta
      data: {"type":"response.reasoning_text.delta","output_index":0,"item_id":"rs_ds_1","delta":"latte price"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_ds1","status":"completed","output":[{"type":"reasoning","id":"rs_ds_1","content":[{"type":"reasoning_text","text":"Check latte price"}]},{"type":"function_call","id":"fc_ds_1","call_id":"call_ds_r1","name":"lookup_price","arguments":"{\\"item\\":\\"latte\\"}"}],"usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16}}}

      """
    let dsRespTurn1Answer = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_ds2","status":"completed","output":[{"type":"reasoning","id":"rs_ds_2","summary":[],"content":[{"type":"reasoning_text","text":"Format answer"}]},{"type":"message","id":"m_ds_2","role":"assistant","content":[{"type":"output_text","text":"Latte is 5."}]}],"usage":{"input_tokens":14,"output_tokens":5,"total_tokens":19}}}

      """
    let dsRespTurn2Answer =
      #"{"id":"r_ds3","status":"completed","output":[{"type":"message","id":"m_ds_3","role":"assistant","content":[{"type":"output_text","text":"You're welcome."}]}],"usage":{"input_tokens":18,"output_tokens":3,"total_tokens":21}}"#
    let dsRespTransport = StubHTTPTransport([
      .stream(chunks: [Data(dsRespToolRound1.utf8)]),
      .stream(chunks: [Data(dsRespTurn1Answer.utf8)]),
      .json(body: dsRespTurn2Answer),
    ])
    let dsRespModel = RemoteEndpoint.deepSeek(
      authentication: .apiKey("ds-resp-key"),
      transport: dsRespTransport,
    ).responsesModel(id: "deepseek-flash")
    let dsRespSession = LanguageModelSession(model: dsRespModel, tools: [PresetPriceTool()])
    let dsTurn1 = try await dsRespSession.respond(to: "How much is a latte?")
    #expect(dsTurn1.content == "Latte is 5.")
    // Verify `"summary": []` fell back to `"content"` (`reasoning_text`) for visible transcript reasoning too.
    let visibleReasonings = dsRespSession.transcript.compactMap { entry -> String? in
      guard case .reasoning(let reasoning) = entry else { return nil }
      return reasoning.segments.compactMap { segment -> String? in
        if case .text(let part) = segment { return part.content }
        return nil
      }.joined()
    }
    #expect(visibleReasonings.contains("Format answer"))
    let dsTurn2 = try await dsRespSession.respond(to: "Thanks")
    #expect(dsTurn2.content == "You're welcome.")

    try #require(dsRespTransport.recordedRequests.count == 3)
    let dsRespReq2 = try TestJSON.parse(try #require(dsRespTransport.recordedRequests[1].body))
    let dsRespReq2Input = try #require(dsRespReq2["input"]?.arrayValue)
    let replayedRound1Reasoning = try #require(dsRespReq2Input.first { $0["type"] == .string("reasoning") })
    #expect(replayedRound1Reasoning["content"]?[0]?["type"] == .string("reasoning_text"))
    #expect(replayedRound1Reasoning["content"]?[0]?["text"] == .string("Check latte price"))
    #expect(replayedRound1Reasoning["encrypted_content"] == nil)
    #expect(replayedRound1Reasoning["summary"] == nil)

    let dsRespReq3 = try TestJSON.parse(try #require(dsRespTransport.recordedRequests[2].body))
    let dsRespReq3Input = try #require(dsRespReq3["input"]?.arrayValue)
    let replayedAllTurnReasonings = dsRespReq3Input.filter { $0["type"] == .string("reasoning") }
    try #require(replayedAllTurnReasonings.count == 2)
    #expect(replayedAllTurnReasonings[0]["content"]?[0]?["text"] == .string("Check latte price"))
    #expect(replayedAllTurnReasonings[1]["content"]?[0]?["text"] == .string("Format answer"))

    // Invalid custom DeepSeek URL fails fast before auth; keyless identity excludes secrets/observers.
    let authCalls = Mutex<Int>(0)
    do {
      _ = try RemoteEndpoint.deepSeek(
        baseURL: try #require(URL(string: "ftp://api.deepseek.com")),
        authentication: .apiKey {
          authCalls.withLock { $0 += 1 }
          return "unused"
        },
      )
      Issue.record("Expected invalidConfiguration for invalid DeepSeek baseURL")
    } catch RemoteModelError.invalidConfiguration {}
    #expect(authCalls.withLock { $0 } == 0)

    let dsA = RemoteEndpoint.deepSeek(authentication: .apiKey("k1")).chatModel(id: "deepseek-flash") {
      $0.tokenUsageObserver = { _ in }
    }
    let dsB = RemoteEndpoint.deepSeek(
      authentication: .apiKey("k2"),
      extraHeaders: ["X-Trace": "1"],
    ).chatModel(id: "deepseek-flash")
    let dsCustom = proxyEndpoint.chatModel(id: "deepseek-flash")
    let dsDisabled = RemoteEndpoint.deepSeek(authentication: .apiKey("k1")).chatModel(id: "deepseek-flash") {
      $0.compatible.reasoningReplay = .disabled
    }
    #expect(dsDisabled.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(dsDisabled.compatibleOptions?.includesStreamUsage == true)
    #expect(dsA.executorConfiguration == dsB.executorConfiguration)
    #expect(
      Set([
        dsA.executorConfiguration,
        dsB.executorConfiguration,
        dsCustom.executorConfiguration,
        dsDisabled.executorConfiguration,
      ]).count == 3)
  }

  @Test("Ollama and vLLM presets use local defaults, legacy max_tokens, reasoning dialect replay, and full overrides")
  func ollamaAndVLLMPresetsAndOverrides() async throws {
    let toolRoundSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning":"Local thought step"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_ol_1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"matcha\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let turn1AnswerSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning":"Wrap up"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"content":"Matcha is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let turn2AnswerSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Follow-up."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let ollamaTransport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"qwen3:8b","owned_by":"ollama"}]}"#),
      .stream(chunks: [Data(toolRoundSSE.utf8)]),
      .stream(chunks: [Data(turn1AnswerSSE.utf8)]),
      .stream(chunks: [Data(turn2AnswerSSE.utf8)]),
    ])

    let ollamaEndpoint = RemoteEndpoint.ollama(transport: ollamaTransport)
    #expect(ollamaEndpoint.baseURL == RemoteEndpoint.ollamaBaseURL)
    #expect(ollamaEndpoint.baseURL.absoluteString == "http://localhost:11434/v1")

    let ollamaModels = try await ollamaEndpoint.listModels(retryPolicy: .disabled)
    #expect(ollamaModels.map(\.id) == ["qwen3:8b"])
    #expect(ollamaTransport.recordedRequests[0].url.absoluteString == "http://localhost:11434/v1/models")
    #expect(ollamaTransport.recordedRequests[0].headers["Authorization"] == nil)

    let defaultOllama = RemoteEndpoint.ollama().chatModel(id: "qwen3:8b")
    #expect(defaultOllama.baseURL == RemoteEndpoint.ollamaBaseURL)
    #expect(defaultOllama.endpointURL.absoluteString == "http://localhost:11434/v1/chat/completions")
    #expect(defaultOllama.compatibleOptions == .ollama)

    let ollamaChat = ollamaEndpoint.chatModel(id: "qwen3:8b")
    let session = LanguageModelSession(model: ollamaChat, tools: [PresetPriceTool()])
    let turn1 = try await session.respond(
      to: "Price of matcha?",
      options: GenerationOptions(maximumResponseTokens: 200),
    )
    #expect(turn1.content == "Matcha is 5.")
    let turn2 = try await session.respond(to: "Thanks!")
    #expect(turn2.content == "Follow-up.")

    try #require(ollamaTransport.recordedRequests.count == 4)
    #expect(ollamaTransport.recordedRequests[1].url.absoluteString == "http://localhost:11434/v1/chat/completions")
    #expect(ollamaTransport.recordedRequests[1].headers["Authorization"] == nil)

    let req1Body = try TestJSON.parse(try #require(ollamaTransport.recordedRequests[1].body))
    #expect(req1Body["max_tokens"] == .integer(200))
    #expect(req1Body["max_completion_tokens"] == nil)
    #expect(req1Body["stream_options"]?["include_usage"] == .bool(true))

    // Active tool round replays `reasoning`.
    let req2Body = try TestJSON.parse(try #require(ollamaTransport.recordedRequests[2].body))
    let req2Assistant = try #require(req2Body["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(req2Assistant["reasoning"] == .string("Local thought step"))
    #expect(req2Assistant["reasoning_content"] == nil)

    // Subsequent user turn omits prior-turn reasoning under default `.currentTurn` scope.
    let req3Body = try TestJSON.parse(try #require(ollamaTransport.recordedRequests[3].body))
    for msg in try #require(req3Body["messages"]?.arrayValue) where msg["role"] == .string("assistant") {
      #expect(msg["reasoning"] == nil)
    }

    // Ollama Cloud / custom host + option overrides (tagged reasoning + omit stream_options) + Responses preset.
    let customOllamaTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-think-split.sse", chunking: .whole),
      .stream(
        chunks: [
          Data(
            """
            event: response.completed
            data: {"type":"response.completed","response":{"id":"resp_ol","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Ollama responses"}]}]}}

            """.utf8)
        ]),
    ])
    let cloudEndpoint = try RemoteEndpoint.ollama(
      baseURL: try #require(URL(string: "https://ollama.com/v1")),
      authentication: .apiKey("ollama-cloud-key"),
      transport: customOllamaTransport,
    )
    let taggedOllama = cloudEndpoint.chatModel(id: "deepseek-r1:8b") {
      $0.compatible.extractsTaggedReasoning = true
      $0.compatible.includesStreamUsage = false
    }
    #expect(taggedOllama.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(taggedOllama.compatibleOptions?.reasoningReplay == .replay(scope: .currentTurn, dialect: .reasoning))
    let taggedReply = try await LanguageModelSession(model: taggedOllama).respond(to: "Compute")
    #expect(taggedReply.content == "The answer is 7.")
    #expect(customOllamaTransport.recordedRequests[0].url.absoluteString == "https://ollama.com/v1/chat/completions")
    #expect(customOllamaTransport.recordedRequests[0].headers["Authorization"] == "Bearer ollama-cloud-key")
    let taggedBody = try TestJSON.parse(try #require(customOllamaTransport.recordedRequests[0].body))
    #expect(taggedBody["stream_options"] == nil)

    let ollamaResponses = cloudEndpoint.responsesModel(id: "qwen3:8b")
    #expect(ollamaResponses.baseURL == cloudEndpoint.baseURL)
    #expect(ollamaResponses.endpointURL.absoluteString == "https://ollama.com/v1/responses")
    #expect(ollamaResponses.compatibleOptions == .default)
    let ollamaResponsesReply = try await LanguageModelSession(model: ollamaResponses).respond(to: "Hi")
    #expect(ollamaResponsesReply.content == "Ollama responses")
    let defaultOllamaResponses = RemoteEndpoint.ollama().responsesModel(id: "qwen3:8b")
    #expect(defaultOllamaResponses.baseURL == RemoteEndpoint.ollamaBaseURL)
    #expect(defaultOllamaResponses.endpointURL.absoluteString == "http://localhost:11434/v1/responses")

    // vLLM defaults to http://localhost:8000/v1, .none auth (optional Bearer), max_tokens, and reasoning replay.
    let vllmTransport = StubHTTPTransport([
      .json(
        body: #"{"choices":[{"message":{"content":"vLLM reply","reasoning":"vLLM step"},"finish_reason":"stop"}]}"#),
      .json(body: #"{"choices":[{"message":{"content":"vLLM next"},"finish_reason":"stop"}]}"#),
      .stream(
        chunks: [
          Data(
            """
            event: response.completed
            data: {"type":"response.completed","response":{"id":"resp_vllm","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"vLLM responses"}]}]}}

            """.utf8)
        ]),
    ])
    let vllmEndpoint = RemoteEndpoint.vLLM(authentication: .apiKey("vllm-key"), transport: vllmTransport)
    #expect(vllmEndpoint.baseURL == RemoteEndpoint.vLLMBaseURL)
    #expect(vllmEndpoint.baseURL.absoluteString == "http://localhost:8000/v1")

    let vllmChat = vllmEndpoint.chatModel(id: "Qwen/Qwen3-8B") {
      $0.compatible.reasoningReplay = .replay(scope: .allTurns, dialect: .reasoning)
    }
    #expect(vllmChat.compatibleOptions?.usesLegacyMaxTokens == true)
    let vllmSession = LanguageModelSession(model: vllmChat)
    _ = try await vllmSession.respond(to: "First", options: GenerationOptions(maximumResponseTokens: 100))
    _ = try await vllmSession.respond(to: "Second")

    let vllmResponses = vllmEndpoint.responsesModel(id: "Qwen/Qwen3-8B")
    let vllmResponsesReply = try await LanguageModelSession(model: vllmResponses).respond(to: "Hi")
    #expect(vllmResponsesReply.content == "vLLM responses")
    let defaultVLLMChat = RemoteEndpoint.vLLM().chatModel(id: "Qwen/Qwen3-8B")
    #expect(defaultVLLMChat.baseURL == RemoteEndpoint.vLLMBaseURL)
    #expect(defaultVLLMChat.endpointURL.absoluteString == "http://localhost:8000/v1/chat/completions")
    let defaultVLLMResponses = RemoteEndpoint.vLLM().responsesModel(id: "Qwen/Qwen3-8B")
    #expect(defaultVLLMResponses.baseURL == RemoteEndpoint.vLLMBaseURL)
    #expect(defaultVLLMResponses.endpointURL.absoluteString == "http://localhost:8000/v1/responses")

    try #require(vllmTransport.recordedRequests.count == 3)
    #expect(vllmTransport.recordedRequests[0].url.absoluteString == "http://localhost:8000/v1/chat/completions")
    #expect(vllmTransport.recordedRequests[0].headers["Authorization"] == "Bearer vllm-key")
    let vllmReq1 = try TestJSON.parse(try #require(vllmTransport.recordedRequests[0].body))
    #expect(vllmReq1["max_tokens"] == .integer(100))
    #expect(vllmReq1["max_completion_tokens"] == nil)
    let vllmReq2 = try TestJSON.parse(try #require(vllmTransport.recordedRequests[1].body))
    let vllmAssistant = try #require(vllmReq2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(vllmAssistant["reasoning"] == .string("vLLM step"))
    #expect(vllmTransport.recordedRequests[2].url.absoluteString == "http://localhost:8000/v1/responses")
  }

  @Test("Presets fail fast on invalid config or turn conflicts, reject HTTP 400 fallback, and interop without generics")
  func crossPresetErrorsIdentityAndNonGenericInterop() async throws {
    let authCalls = Mutex<Int>(0)
    let emptyTransport = StubHTTPTransport([])
    let guardedAuth = RemoteAuthentication.apiKey {
      authCalls.withLock { $0 += 1 }
      return "unused"
    }

    // Invalid custom URLs fail fast with invalidConfiguration before auth/HTTP.
    for bad in ["ftp://localhost:11434/v1", "http:///v1"] {
      let url = try #require(URL(string: bad))
      do {
        _ = try RemoteEndpoint.ollama(baseURL: url, authentication: guardedAuth, transport: emptyTransport)
        Issue.record("Expected invalidConfiguration for Ollama baseURL \(bad)")
      } catch RemoteModelError.invalidConfiguration {}

      do {
        _ = try RemoteEndpoint.vLLM(baseURL: url, authentication: guardedAuth, transport: emptyTransport)
        Issue.record("Expected invalidConfiguration for vLLM baseURL \(bad)")
      } catch RemoteModelError.invalidConfiguration {}
    }

    // Blank model IDs fail fast with invalidConfiguration before auth/HTTP.
    let deepSeekBlank = RemoteEndpoint.deepSeek(
      authentication: guardedAuth,
      transport: emptyTransport,
    ).chatModel(id: "  ")
    let ollamaBlank = RemoteEndpoint.ollama(
      authentication: guardedAuth,
      transport: emptyTransport,
    ).chatModel(id: "")
    let vllmBlank = RemoteEndpoint.vLLM(
      authentication: guardedAuth,
      transport: emptyTransport,
    ).responsesModel(id: "\n")
    for session in [
      LanguageModelSession(model: deepSeekBlank),
      LanguageModelSession(model: ollamaBlank),
      LanguageModelSession(model: vllmBlank),
    ] {
      do {
        _ = try await session.respond(to: "Hi")
        Issue.record("Expected invalidConfiguration for blank model ID")
      } catch RemoteModelError.invalidConfiguration {}
    }

    // Per-turn conflicts fail with invalidRequest before auth/HTTP.
    let ollamaGuarded = RemoteEndpoint.ollama(
      authentication: guardedAuth,
      transport: emptyTransport,
    ).chatModel(id: "qwen3:8b")
    do {
      _ = try await LanguageModelSession(model: ollamaGuarded).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(top: 20)),
      )
      Issue.record("Expected invalidRequest for top-K on Ollama Chat")
    } catch RemoteModelError.invalidRequest {}

    let vllmGuarded = RemoteEndpoint.vLLM(
      authentication: guardedAuth,
      transport: emptyTransport,
    ).responsesModel(id: "Qwen/Qwen3-8B")
    do {
      _ = try await LanguageModelSession(model: vllmGuarded).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(probabilityThreshold: 0.9, seed: 1)),
      )
      Issue.record("Expected invalidRequest for seed on vLLM Responses")
    } catch RemoteModelError.invalidRequest {}

    #expect(authCalls.withLock { $0 } == 0)
    #expect(emptyTransport.recordedRequests.isEmpty)

    // HTTP 400 propagates directly on DeepSeek and Ollama with zero fallback retries (ADR 0003).
    let ds400Transport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Invalid reasoning replay","code":"invalid_request_error"}}"#)
    ])
    let ds400 = RemoteEndpoint.deepSeek(
      authentication: .apiKey("k"),
      transport: ds400Transport,
    ).chatModel(id: "deepseek-flash")
    do {
      _ = try await LanguageModelSession(model: ds400).respond(to: "Hi")
      Issue.record("Expected HTTP 400 on DeepSeek")
    } catch let error as RemoteModelError {
      guard case .httpError(let statusCode, _, _, _) = error else {
        Issue.record("Expected httpError(400), got \(error)")
        return
      }
      #expect(statusCode == 400)
    }
    #expect(ds400Transport.recordedRequests.count == 1)

    // Concrete non-generic collection interop and keyless Executor.Configuration identity across all presets.
    let openAI = RemoteEndpoint.openAI(authentication: .none)
    let deepSeek = RemoteEndpoint.deepSeek(authentication: .apiKey("ds"))
    let ollama = RemoteEndpoint.ollama()
    let vLLM = RemoteEndpoint.vLLM()

    let chatModels: [OpenAIChatCompletionsModel] = [
      openAI.chatModel(id: "gpt-6-luna"),
      openAI.compatibleChatModel(id: "custom"),
      deepSeek.chatModel(id: "deepseek-flash"),
      ollama.chatModel(id: "qwen3:8b"),
      vLLM.chatModel(id: "qwen3:8b"),
    ]
    #expect(chatModels.count == 5)
    #expect(Set(chatModels.map(\.executorConfiguration)).count == 5)
    #expect(chatModels[0].compatibleOptions == nil)
    #expect(chatModels[1].compatibleOptions == .default)
    #expect(chatModels[2].compatibleOptions == .deepSeek)
    #expect(chatModels[3].compatibleOptions == .ollama)
    #expect(chatModels[4].compatibleOptions == .vLLM)

    let ollamaKeylessA = RemoteEndpoint.ollama().chatModel(id: "qwen3:8b") {
      $0.tokenUsageObserver = { _ in }
    }
    let ollamaKeylessB = RemoteEndpoint.ollama(
      authentication: .apiKey("secret"),
      extraHeaders: ["X-A": "1"],
      transport: emptyTransport,
    ).chatModel(id: "qwen3:8b")
    #expect(ollamaKeylessA.executorConfiguration == ollamaKeylessB.executorConfiguration)

    let responsesModels: [OpenAIResponsesModel] = [
      openAI.responsesModel(id: "gpt-6-luna"),
      openAI.compatibleResponsesModel(id: "custom"),
      deepSeek.responsesModel(id: "deepseek-flash"),
      ollama.responsesModel(id: "qwen3:8b"),
      vLLM.responsesModel(id: "qwen3:8b"),
    ]
    #expect(responsesModels.count == 5)
    #expect(Set(responsesModels.map(\.executorConfiguration)).count == 5)
    #expect(responsesModels[0].compatibleOptions == nil)
    #expect(responsesModels[1].compatibleOptions == .default)
    #expect(responsesModels[2].compatibleOptions == .deepSeek)
    #expect(responsesModels[3].compatibleOptions == .default)
    #expect(responsesModels[4].compatibleOptions == .default)
  }

  @Test("Vendor preset configure closures preserve sibling defaults across DeepSeek, Ollama, and vLLM")
  func presetPreservingConfigureClosures() {
    let deepSeek = RemoteEndpoint.deepSeek(authentication: .apiKey("sk-ds"))
    let ollama = RemoteEndpoint.ollama()
    let vLLM = RemoteEndpoint.vLLM()

    let dsChatOptions = deepSeek.chatModel(id: "deepseek-flash") {
      #expect($0.structuredOutput == .jsonObject)
      #expect($0.tools.schema.strict == false)
      #expect($0.compatible == .deepSeek)
      $0.execution.retryPolicy = .disabled
    }
    #expect(dsChatOptions.options.execution.retryPolicy == .disabled)
    #expect(dsChatOptions.options.structuredOutput == .jsonObject)
    #expect(dsChatOptions.options.tools.schema.strict == false)
    #expect(dsChatOptions.compatibleOptions == .deepSeek)

    let dsChatCompatible = deepSeek.chatModel(id: "deepseek-flash") {
      $0.execution.retryPolicy = .disabled
      $0.compatible.reasoningReplay = .disabled
    }
    #expect(dsChatCompatible.options.execution.retryPolicy == .disabled)
    #expect(dsChatCompatible.options.structuredOutput == .jsonObject)
    #expect(dsChatCompatible.options.tools.schema.strict == false)
    #expect(dsChatCompatible.compatibleOptions?.reasoningReplay == .disabled)
    #expect(dsChatCompatible.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(dsChatCompatible.compatibleOptions?.includesStreamUsage == true)
    #expect(dsChatCompatible.compatibleOptions?.extractsTaggedReasoning == false)

    let dsResponsesOptions = deepSeek.responsesModel(id: "deepseek-flash") {
      #expect($0.reasoningScope == .allTurns)
      #expect($0.tools.schema.strict == false)
      #expect($0.compatible == .deepSeek)
      $0.execution.retryPolicy = .disabled
    }
    #expect(dsResponsesOptions.options.execution.retryPolicy == .disabled)
    #expect(dsResponsesOptions.options.reasoningScope == .allTurns)
    #expect(dsResponsesOptions.options.tools.schema.strict == false)
    #expect(dsResponsesOptions.compatibleOptions == .deepSeek)

    let dsResponsesCompatible = deepSeek.responsesModel(id: "deepseek-flash") {
      $0.compatible.requestsEncryptedReasoning = true
    }
    #expect(dsResponsesCompatible.compatibleOptions?.requestsEncryptedReasoning == true)
    #expect(dsResponsesCompatible.compatibleOptions?.replaysUnsignedReasoningText == true)
    #expect(dsResponsesCompatible.options == .deepSeek)

    let ollamaChat = ollama.chatModel(id: "qwen3:8b") {
      #expect($0.compatible == .ollama)
      $0.execution.retryPolicy = .disabled
      $0.compatible.extractsTaggedReasoning = true
    }
    #expect(ollamaChat.options.execution.retryPolicy == .disabled)
    #expect(ollamaChat.compatibleOptions?.extractsTaggedReasoning == true)
    #expect(ollamaChat.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(ollamaChat.compatibleOptions?.includesStreamUsage == true)
    #expect(ollamaChat.compatibleOptions?.reasoningReplay == .replay(scope: .currentTurn, dialect: .reasoning))

    let vLLMChat = vLLM.chatModel(id: "Qwen/Qwen3-8B") {
      #expect($0.compatible == .vLLM)
      $0.execution.retryPolicy = .disabled
      $0.compatible.reasoningReplay = .replay(scope: .allTurns, dialect: .reasoning)
    }
    #expect(vLLMChat.options.execution.retryPolicy == .disabled)
    #expect(vLLMChat.compatibleOptions?.reasoningReplay == .replay(scope: .allTurns, dialect: .reasoning))
    #expect(vLLMChat.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(vLLMChat.compatibleOptions?.includesStreamUsage == true)
  }

  @Test(
    "DeepSeek Chat classifies insufficient_system_resource and aborted as interrupted in streaming and unary replies, blocking tool dispatch"
  )
  func deepSeekInterruptedFinishReasonsReportInterruptionAndBlockTools() async throws {
    final class ToolCallCounter: Sendable {
      private let storage = Mutex<Int>(0)
      var count: Int { storage.withLock { $0 } }
      func increment() { storage.withLock { $0 += 1 } }
    }

    for reason in ["insufficient_system_resource", "aborted"] {
      let streamTextSSE = """
        data: {"choices":[{"index":0,"delta":{"content":"Partial answer"},"finish_reason":null}]}

        data: {"choices":[{"index":0,"delta":{"content":" cut off"},"finish_reason":"\(reason)"}],"usage":{"prompt_tokens":11,"completion_tokens":4,"total_tokens":15}}

        data: [DONE]

        """
      let streamToolSSE = """
        data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"tea\\"}"}}]},"finish_reason":"\(reason)"}]}

        data: [DONE]

        """
      let unaryTextJSON = """
        {"choices":[{"index":0,"message":{"role":"assistant","content":"Truncated unary"},"finish_reason":"\(reason)"}],"usage":{"prompt_tokens":7,"completion_tokens":3,"total_tokens":10}}
        """
      let unaryToolJSON = """
        {"choices":[{"index":0,"message":{"role":"assistant","tool_calls":[{"id":"call_2","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"tea\\"}"}}]},"finish_reason":"\(reason)"}]}
        """

      let observedUsages = Mutex<[RemoteTokenUsage]>([])
      let toolCalls = ToolCallCounter()
      let transport = StubHTTPTransport([
        .stream(chunks: [Data(streamTextSSE.utf8)]),
        .stream(chunks: [Data(streamToolSSE.utf8)]),
        .json(body: unaryTextJSON),
        .json(body: unaryToolJSON),
      ])

      let model = RemoteEndpoint.deepSeek(
        authentication: .apiKey("sk-deepseek"),
        transport: transport,
      ).chatModel(id: "deepseek-flash") {
        $0.execution.retryPolicy = .disabled
        $0.compatible.extractsTaggedReasoning = true
        $0.tokenUsageObserver = { usage in observedUsages.withLock { $0.append(usage) } }
      }

      for prompt in ["Stream text", "Stream tool", "Unary text", "Unary tool"] {
        let session = LanguageModelSession(
          model: model,
          tools: [PresetPriceTool(onCall: { toolCalls.increment() })],
        )
        do {
          _ = try await session.respond(to: prompt)
          Issue.record("Expected streamInterrupted for DeepSeek finish_reason=\(reason) on \(prompt)")
        } catch let error as RemoteModelError {
          guard case .streamInterrupted(let message) = error else {
            Issue.record("Expected streamInterrupted for \(reason) on \(prompt), got \(error)")
            continue
          }
          #expect(message.contains(reason))
        }
      }

      #expect(toolCalls.count == 0)
      let usages = observedUsages.withLock { $0 }
      try #require(usages.count == 2)
      #expect(usages[0].totalTokens == 15)
      #expect(usages[1].totalTokens == 10)
    }
  }

  @Test("Live test optional base URL helper distinguishes unset values from malformed URLs")
  func liveEnvOptionalHTTPURLRejectsMalformedBaseURL() throws {
    #expect(try CompatibleLiveEnv.parseOptionalHTTPURL(nil, key: "RFM_LIVE_OPENROUTER_BASE_URL") == nil)
    #expect(try CompatibleLiveEnv.parseOptionalHTTPURL("   \n ", key: "RFM_LIVE_OPENROUTER_BASE_URL") == nil)

    let valid = try CompatibleLiveEnv.parseOptionalHTTPURL(
      "https://proxy.example.test/openrouter/v1",
      key: "RFM_LIVE_OPENROUTER_BASE_URL",
    )
    #expect(valid?.absoluteString == "https://proxy.example.test/openrouter/v1")

    for bad in ["not a url", "ftp://user:secret@proxy.example.test/v1?token=abc", "https://"] {
      do {
        _ = try CompatibleLiveEnv.parseOptionalHTTPURL(bad, key: "RFM_LIVE_DEEPSEEK_BASE_URL")
        Issue.record("Expected invalidBaseURL for malformed value")
      } catch let error as CompatibleLiveEnvError {
        #expect(error == .invalidBaseURL(key: "RFM_LIVE_DEEPSEEK_BASE_URL"))
        #expect(!error.description.contains("secret"))
        #expect(!error.description.contains("token=abc"))
        #expect(error.description.contains("RFM_LIVE_DEEPSEEK_BASE_URL"))
      }
    }

    #expect(try CompatibleLiveEnv.parseOpenRouterRegion(nil, key: "RFM_LIVE_OPENROUTER_REGION") == .global)
    #expect(try CompatibleLiveEnv.parseOpenRouterRegion(" EU ", key: "RFM_LIVE_OPENROUTER_REGION") == .eu)
    #expect(try CompatibleLiveEnv.parseOpenRouterRegion("us", key: "RFM_LIVE_OPENROUTER_REGION") == .us)
    do {
      _ = try CompatibleLiveEnv.parseOpenRouterRegion("eu-west-secret", key: "RFM_LIVE_OPENROUTER_REGION")
      Issue.record("Expected invalidOpenRouterRegion for unrecognized region value")
    } catch let error as CompatibleLiveEnvError {
      #expect(error == .invalidOpenRouterRegion(key: "RFM_LIVE_OPENROUTER_REGION"))
      #expect(!error.description.contains("eu-west-secret"))
      #expect(error.description.contains("RFM_LIVE_OPENROUTER_REGION"))
    }
  }
}
