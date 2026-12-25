import Foundation
import FoundationModels
// Verifies single-import public API ergonomics for all OpenAI public types without `@testable`.
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

private final class StaticProbeTool: Tool, Sendable {
  let name = "ping_tool"
  let description = "Ping a target."
  private let callCountStorage = Mutex<Int>(0)

  var callCount: Int {
    callCountStorage.withLock { $0 }
  }

  @Generable
  struct Arguments {
    @Guide(description: "Target name")
    var target: String

    @Guide(description: "Retry count 1..5", .range(1...5))
    var retries: Int?
  }

  func call(arguments: Arguments) async throws -> String {
    callCountStorage.withLock { $0 += 1 }
    return "{\"pong\":\"\(arguments.target)\"}"
  }
}

private final class OptionalProbeTool: Tool, Sendable {
  let name = "probe"
  let description = "Look up the current target."
  let calls = Mutex<Int>(0)

  @Generable
  struct Arguments {
    var target: String?
  }

  func call(arguments: Arguments) async throws -> String {
    calls.withLock { $0 += 1 }
    return "ok"
  }
}

private final class LargeIntTool: Tool, Sendable {
  let name = "large_int_tool"
  let description = "Accepts a large bounded integer."
  let receivedIDs = Mutex<[Int]>([])

  @Generable
  struct Arguments {
    @Guide(description: "Bounded ID", .range(9_007_199_254_740_993...9_007_199_254_740_995))
    var id: Int
  }

  func call(arguments: Arguments) async throws -> String {
    receivedIDs.withLock { $0.append(arguments.id) }
    return "\(arguments.id)"
  }
}

@Generable
private struct StaticGuidedOutput {
  @Guide(description: "Label")
  var label: String

  @Guide(description: "Count 1..5", .range(1...5))
  var count: Int
}

@Suite("OpenAI Static Options")
struct OpenAIStaticOptionsTests {
  @Test("Unsupported OpenAI sampling fails before authentication or HTTP", arguments: [true, false])
  func rejectsUnsupportedSampling(chat: Bool) async throws {
    let unsupported: [(GenerationOptions, String)] = [
      (.init(samplingMode: .random(top: 40)), "top-K"),
      (.init(samplingMode: .random(top: 40, seed: 42)), "top-K"),
      (.init(samplingMode: .random(probabilityThreshold: 0.9, seed: chat ? UInt64.max : 42)), "seed"),
    ]
    let lookups = Mutex(0)
    let response = try StubHTTPResponse.sseFixture(
      named: chat ? "openai-chat-basic-stream.sse" : "openai-responses-basic-stream.sse"
    )
    let transport = StubHTTPTransport(Array(repeating: response, count: unsupported.count))
    let endpoint = RemoteEndpoint.openAI(
      authentication: .apiKey {
        lookups.withLock { $0 += 1 }
        return "unused"
      },
      transport: transport,
    )
    for (options, field) in unsupported {
      let session =
        chat
        ? LanguageModelSession(model: OpenAIChatCompletionsModel(id: "test", endpoint: endpoint))
        : LanguageModelSession(model: OpenAIResponsesModel(id: "test", endpoint: endpoint))
      do {
        try await session.respond(to: "Hi", options: options)
        Issue.record("Expected an unsupported \(field) error")
      } catch let error as RemoteModelError {
        guard case .invalidRequest(let message) = error else { throw error }
        #expect(message.contains(field))
        #expect(error.statusCode == nil)
        #expect(!error.isRetryable)
      }
    }
    #expect(lookups.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("HTTP 400 parameter and schema rejections propagate immediately without automatic stripping or fallback")
  func http400NeverAutoStripsOrFallsBack() async throws {
    let chatTransport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Unsupported parameter: max_completion_tokens"}}"#)
    ])
    let chatModel = OpenAIChatCompletionsModel(
      id: "strict-chat",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        authentication: .apiKey("sk-strict"),
        transport: chatTransport,
      ),
    )
    do {
      try await LanguageModelSession(model: chatModel).respond(
        to: "Hi",
        options: GenerationOptions(maximumResponseTokens: 64),
      )
      Issue.record("Expected failure without automatic retry")
    } catch is RemoteModelError {
      #expect(chatTransport.recordedRequests.count == 1)
    }

    let respTransport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Unsupported schema in text.format"}}"#)
    ])
    let respModel = OpenAIResponsesModel(
      id: "strict-resp",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        authentication: .apiKey("sk-strict"),
        transport: respTransport,
      ),
    )
    do {
      try await LanguageModelSession(model: respModel).respond(to: "Hi", generating: StaticGuidedOutput.self)
      Issue.record("Expected failure without automatic retry")
    } catch is RemoteModelError {
      #expect(respTransport.recordedRequests.count == 1)
    }
  }

  @Test("Overriding a shared schema preset for Chat tools leaves strict output hints intact")
  func chatStaticOptionsConfigureWirePayload() async throws {
    let okSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"{\\"label\\":\\"ok\\",\\"count\\":3}"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(okSSE.utf8)])])
    let schema = OpenAIJSONSchemaOptions(constraintEncoding: .descriptionHints)
    var options = OpenAIChatCompletionsModel.Options(
      structuredOutput: .jsonSchema(schema),
      tools: .init(schema: schema, parallelToolCalls: false),
      compatibility: .init(usesLegacyMaxTokens: true, includesStreamUsage: false),
    )
    options.tools.schema.strict = false
    options.tools.schema.constraintEncoding = .keywords
    let model = OpenAIChatCompletionsModel(
      id: "compat-chat",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
        authentication: .apiKey { "sk-lazy-key" },
        transport: transport,
      ),
      options: options,
    )
    let session = LanguageModelSession(model: model, tools: [StaticProbeTool()])
    let response = try await session.respond(
      to: "Produce item",
      generating: StaticGuidedOutput.self,
      options: GenerationOptions(
        samplingMode: .random(probabilityThreshold: 0.9, seed: 42),
        temperature: 0.7, maximumResponseTokens: 256, toolCallingMode: .required,
      ),
    )
    #expect(response.content.label == "ok")
    #expect(response.content.count == 3)
    #expect(transport.recordedRequests.count == 1)

    let body = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(body["temperature"] == .double(0.7))
    #expect(body["top_p"] == .double(0.9))
    #expect(body["seed"] == .integer(42))
    #expect(body["max_completion_tokens"] == nil)
    #expect(body["max_tokens"] == .integer(256))
    #expect(body["stream"] == .bool(true))
    #expect(body["stream_options"] == nil)
    #expect(body["parallel_tool_calls"] == .bool(false))
    #expect(body["tool_choice"] == .string("required"))

    #expect(body["response_format"]?["json_schema"]?["strict"] == .bool(true))
    let outputSchema = try #require(body["response_format"]?["json_schema"]?["schema"]?.objectValue)
    #expect(outputSchema["properties"]?["count"]?["minimum"] == nil)
    #expect(outputSchema["properties"]?["count"]?["description"]?.stringValue?.contains("Minimum value: 1.") == true)

    let toolsArr = try #require(body["tools"]?.arrayValue)
    #expect(toolsArr[0]["function"]?["strict"] == nil)
    let toolParams = try #require(toolsArr[0]["function"]?["parameters"]?.objectValue)
    #expect(toolParams["required"] == .array([.string("target")]))
    #expect(toolParams["properties"]?["retries"]?["type"] == .string("integer"))
    #expect(toolParams["properties"]?["retries"]?["minimum"] == .integer(1))
    #expect(toolParams["properties"]?["retries"]?["maximum"] == .integer(5))
  }

  @Test("Responses preserves output bounds and item IDs when only non-strict tools request hints")
  func responsesStaticOptionsConfigureWirePayload() async throws {
    let toolSSE = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"fc_srv_1","type":"function_call","call_id":"call_r1","name":"ping_tool","arguments":"{\\"target\\":\\"venus\\",\\"retries\\":2}"}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_tool","status":"completed","usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16}}}

      data: [DONE]

      """
    let finalSSE = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_final","type":"message","role":"assistant","content":[{"type":"output_text","text":"{\\"label\\":\\"venus\\",\\"count\\":2}"}]}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_final","status":"completed","usage":{"input_tokens":20,"output_tokens":5,"total_tokens":25}}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(toolSSE.utf8)]),
      .stream(chunks: [Data(finalSSE.utf8)]),
    ])
    let model = OpenAIResponsesModel(
      id: "compat-responses",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
        authentication: .headers { ["api-key": "azure-style-key"] },
        transport: transport,
      ),
      options: .init(tools: .init(schema: .init(strict: false, constraintEncoding: .descriptionHints))),
    )
    let session = LanguageModelSession(model: model, tools: [StaticProbeTool()])
    let result = try await session.respond(
      to: "Ping venus", generating: StaticGuidedOutput.self,
      options: GenerationOptions(samplingMode: .random(probabilityThreshold: 0.9)),
    )
    #expect(result.content.label == "venus")
    #expect(result.content.count == 2)
    #expect(transport.recordedRequests.count == 2)

    #expect(transport.recordedRequests[0].headers["api-key"] == "azure-style-key")
    #expect(transport.recordedRequests[0].headers["Authorization"] == nil)

    let req1 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(req1["store"] == .bool(false))
    #expect(req1["top_p"] == .double(0.9))
    #expect(req1["seed"] == nil)
    #expect(req1["include"] == nil)
    #expect(req1["stream"] == .bool(true))
    #expect(req1["text"]?["format"]?["strict"] == .bool(true))
    #expect(req1["text"]?["format"]?["schema"]?["properties"]?["count"]?["minimum"] == .integer(1))
    let toolObj = try #require(req1["tools"]?.arrayValue?.first?.objectValue)
    #expect(toolObj["strict"] == .bool(false))
    #expect(toolObj["parameters"]?["required"] == .array([.string("target")]))
    let retries = try #require(toolObj["parameters"]?["properties"]?["retries"])
    #expect(retries["type"] == .string("integer"))
    #expect(retries["minimum"] == nil)
    #expect(retries["description"]?.stringValue?.contains("Minimum value: 1.") == true)

    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let fcItem = try #require(
      req2["input"]?.arrayValue?.first(where: { $0["type"] == .string("function_call") })?.objectValue
    )
    #expect(fcItem["id"] == .string("fc_srv_1"))
    #expect(fcItem["call_id"] == .string("call_r1"))
  }

  @Test(
    "Malformed wire arguments do not invoke a tool that accepts {}",
    arguments: ["[1]", "null", "{}", "\"\"", "\"[1]\""],
  )
  func malformedOptionalToolArguments(_ arguments: String) async throws {
    let chatCall = #"{"index":0,"id":"call","type":"function","function":{"name":"probe","arguments":\#(arguments)}}"#
    let chatUsage = #""usage":{"prompt_tokens":20,"completion_tokens":5}"#
    let chatSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[\(chatCall)]},"finish_reason":"tool_calls"}]}

      data: {"choices":[],\(chatUsage)}

      data: [DONE]

      """
    let chatSSEExpectsWireError = arguments == "[1]" || arguments == "{}"
    try await assertInvalidOptionalToolCall(
      .stream(chunks: [Data(chatSSE.utf8)]), chat: true, expectsWireError: chatSSEExpectsWireError,
    )
    let unaryExpectsWireError = arguments == "[1]" || arguments == "null" || arguments == "{}"
    try await assertInvalidOptionalToolCall(
      .json(
        body: #"{"choices":[{"message":{"tool_calls":[\#(chatCall)]},"finish_reason":"tool_calls"}],\#(chatUsage)}"#),
      chat: true,
      expectsWireError: unaryExpectsWireError,
    )

    let item = #"{"type":"function_call","id":"fc","call_id":"call","name":"probe","arguments":\#(arguments)}"#
    let result = #"{"status":"completed","output":[\#(item)],"usage":{"input_tokens":20,"output_tokens":5}}"#
    let responsesSSE = """
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"call","name":"probe","arguments":""}}

      data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc","delta":"{}"}

      data: {"type":"response.completed","response":\(result)}

      """
    try await assertInvalidOptionalToolCall(
      .stream(chunks: [Data(responsesSSE.utf8)]), chat: false, expectsWireError: true,
    )
    try await assertInvalidOptionalToolCall(
      .json(body: result), chat: false, expectsWireError: unaryExpectsWireError,
    )
  }

  @Test("No adapter executes a tool disabled for the current turn")
  func disabledToolCannotRun() async throws {
    let replies = [
      #"{"choices":[{"message":{"tool_calls":[{"id":"call","function":{"name":"probe","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#,
      #"{"status":"completed","output":[{"type":"function_call","call_id":"call","name":"probe","arguments":"{}"}]}"#,
      #"{"status":"requires_action","steps":[{"type":"function_call","id":"call","name":"probe","arguments":{}}]}"#,
    ]
    for (index, reply) in replies.enumerated() {
      let transport = StubHTTPTransport([.json(body: reply), .error(CancellationError())])
      let tool = OptionalProbeTool()
      let session: LanguageModelSession
      if index == 2 {
        let endpoint = RemoteEndpoint.gemini(
          authentication: .none, transport: transport,
        )
        session = LanguageModelSession(model: GeminiInteractionsModel(id: "test", endpoint: endpoint), tools: [tool])
      } else {
        session = try probeSession(chat: index == 0, transport: transport, tool: tool) { _ in }
      }
      await #expect(throws: GeneratedContent.ParsingError.self) {
        try await session.respond(to: "No tools", options: GenerationOptions(toolCallingMode: .disallowed))
      }
      #expect(tool.calls.withLock { $0 } == 0)
      #expect(transport.recordedRequests.count == 1)
    }
  }

  @Test("A content filter blocks even a syntactically valid tool call", arguments: [true, false])
  func filteredToolCannotRun(chat: Bool) async throws {
    let reply =
      chat
      ? #"{"choices":[{"message":{"tool_calls":[{"id":"call","function":{"name":"probe","arguments":"{}"}}]},"finish_reason":"content_filter"}]}"#
      : #"{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":[{"type":"function_call","call_id":"call","name":"probe","arguments":"{}"}]}"#
    let transport = StubHTTPTransport([.json(body: reply), .error(CancellationError())])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: chat, transport: transport, tool: tool) { _ in }
    do {
      try await session.respond(to: "Probe")
      Issue.record("Expected a blocked response")
    } catch LanguageModelError.guardrailViolation {
      #expect(tool.calls.withLock { $0 } == 0)
    }
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Truncated Chat and filtered Responses completion events cannot dispatch tools", arguments: [true, false])
  func incompleteToolEvents(chat: Bool) async throws {
    let frame =
      chat
      ? #"{"choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"probe","arguments":"{}"}}]},"finish_reason":"length"}]}"#
      : #"{"type":"response.completed","response":{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":[{"type":"function_call","call_id":"a","name":"probe","arguments":"{}"}]}}"#
    let transport = StubHTTPTransport([
      .stream(chunks: [Data("data: \(frame)\n\ndata: [DONE]\n\n".utf8)]), .error(CancellationError()),
    ])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: chat, transport: transport, tool: tool) { _ in }
    do {
      try await session.respond(to: "Probe")
      Issue.record("Expected an incomplete or blocked result")
    } catch LanguageModelError.guardrailViolation where !chat {
      #expect(!chat)
    } catch RemoteModelError.streamInterrupted where chat {
      #expect(chat)
    }
    #expect(tool.calls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test(
    "A Chat error finish or an incomplete Responses function prevents dispatch",
    arguments: [true, false], [true, false],
  )
  func unsuccessfulToolFinish(chat: Bool, streaming: Bool) async throws {
    let field = streaming ? "delta" : "message"
    let chatBody =
      #"{"choices":[{"\#(field)":{"tool_calls":[{"id":"a","function":{"name":"probe","arguments":"{}"}}]},"finish_reason":"error"}],"usage":{"prompt_tokens":20}}"#
    let response =
      #"{"status":"completed","output":[{"type":"function_call","call_id":"a","name":"probe","arguments":"{}","status":"incomplete"}]}"#
    let frame = chat ? chatBody : #"{"type":"response.completed","response":\#(response)}"#
    let reply: StubHTTPResponse =
      streaming
      ? .stream(chunks: [Data("data: \(frame)\n\ndata: [DONE]\n\n".utf8)]) : .json(body: chat ? chatBody : response)
    let transport = StubHTTPTransport([
      reply, try .sseFixture(named: chat ? "openai-chat-basic-stream.sse" : "openai-responses-basic-stream.sse"),
    ])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: chat, transport: transport, tool: tool) { _ in
      Issue.record("An error finish must not publish usage")
    }
    await #expect(throws: RemoteModelError.self) { try await session.respond(to: "Probe") }
    #expect(tool.calls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test(
    "A completed function cannot authorize an unfinished response",
    arguments: ["in_progress", "queued", "incomplete"], [true, false],
  )
  func pendingResponseTool(_ status: String, chat: Bool) async throws {
    let body =
      chat
      ? #"{"status":"\#(status)","choices":[{"message":{"tool_calls":[{"id":"a","function":{"name":"probe","arguments":"{}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":20}}"#
      : #"{"status":"\#(status)","output":[{"type":"function_call","status":"completed","call_id":"a","name":"probe","arguments":"{}"}],"usage":{"input_tokens":20}}"#
    let transport = StubHTTPTransport([
      .json(body: body),
      try .sseFixture(named: chat ? "openai-chat-basic-stream.sse" : "openai-responses-basic-stream.sse"),
    ])
    let tool = OptionalProbeTool()
    let usage = Mutex<[Int]>([])
    let session = try probeSession(chat: chat, transport: transport, tool: tool) { value in
      usage.withLock { $0.append(value.inputTokens) }
    }
    await #expect(throws: RemoteModelError.self) { try await session.respond(to: "Probe") }
    #expect(usage.withLock { $0 } == (status == "incomplete" ? [20] : []))
    #expect(tool.calls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  private func toolRound(chat: Bool, answer: String) throws -> StubHTTPResponse {
    let quoted = String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)
    let body =
      chat
      ? #"{"choices":[{"message":{"content":\#(quoted),"tool_calls":[{"id":"a","function":{"name":"probe","arguments":"{}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":20}}"#
      : #"{"status":"completed","output":[{"type":"message","phase":"final_answer","content":[{"type":"output_text","text":\#(quoted)}]},{"type":"function_call","call_id":"a","name":"probe","arguments":"{}"}],"usage":{"input_tokens":20}}"#
    return .json(body: body)
  }

  @Test("Whitespace alone does not require an envelope on a tool-only round", arguments: [true, false])
  func whitespaceOnlyToolRound(chat: Bool) async throws {
    let answer =
      chat
      ? #"{"choices":[{"message":{"content":"{\"value\":42}"},"finish_reason":"stop"}]}"#
      : #"{"status":"completed","output_text":"{\"value\":42}"}"#
    let transport = StubHTTPTransport([try toolRound(chat: chat, answer: " \n\t "), .json(body: answer)])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: chat, transport: transport, tool: tool) { _ in }
    let result = try await session.respond(to: "Probe", generating: Double.self)
    #expect(result.content == 42)
    #expect(tool.calls.withLock { $0 } == 1)
  }

  @Test(
    "An invalid envelope cannot authorize a simultaneous tool call",
    arguments: [true, false], [#"{"value":1e}"#, #"{"extra":42}"#],
  )
  func invalidEnvelopedToolAnswer(chat: Bool, answer: String) async throws {
    let transport = StubHTTPTransport([try toolRound(chat: chat, answer: answer)])
    let tool = OptionalProbeTool()
    let usage = Mutex<[Int]>([])
    let session = try probeSession(chat: chat, transport: transport, tool: tool) { value in
      usage.withLock { $0.append(value.inputTokens) }
    }
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await session.respond(to: "Probe", generating: Double.self)
    }
    #expect(tool.calls.withLock { $0 } == 0)
    #expect(usage.withLock { $0 } == [20])
  }

  @Test(
    "Responses validates distinct output_text before dispatch even without a visible answer",
    arguments: [true, false], ["empty", "whitespace", "commentary"],
  )
  func emptyMessageFallback(streaming: Bool, variant: String) async throws {
    let messages =
      switch variant {
      case "commentary":
        #"{"type":"message","id":"a","phase":"commentary","content":[{"type":"output_text","text":"Checking"}]}"#
      case "whitespace":
        #"{"type":"message","id":"a","content":[{"type":"output_text","text":" "}]},{"type":"message","id":"b","content":[{"type":"output_text","text":"\n"}]}"#
      default:
        #"{"type":"message","id":"a","content":[]},{"type":"message","id":"b","content":[]}"#
      }
    let body = #"""
      {"status":"completed","output_text":"{\"extra\":42}","output":[
        \#(messages),
        {"type":"function_call","call_id":"c","name":"probe","arguments":"{}"}
      ]}
      """#.replacingOccurrences(of: "\n", with: "")
    let event = "data: {\"type\":\"response.completed\",\"response\":\(body)}\n\n"
    let transport = StubHTTPTransport([
      streaming ? .stream(chunks: [Data(event.utf8)]) : .json(body: body),
      .json(body: #"{"status":"completed","output_text":"{\"value\":42}"}"#),
    ])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: false, transport: transport, tool: tool) { _ in }
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await session.respond(to: "Probe", generating: Double.self)
    }
    #expect(tool.calls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Tool replay keeps blank message IDs and includes only distinct aggregate answers", arguments: [true, false])
  func aggregateToolReplay(hasAnswer: Bool) async throws {
    let aggregate = hasAnswer ? #"{\"value\":12}"# : #"Checking \n"#
    let body = #"""
      {"status":"completed","output_text":"\#(aggregate)","output":[
        {"type":"message","id":"note","phase":"commentary","content":[{"type":"output_text","text":"Checking"}]},
        {"type":"message","id":"a","content":[{"type":"output_text","text":" "}]},
        {"type":"message","id":"b","content":[{"type":"output_text","text":"\n"}]},
        {"type":"function_call","id":"fc","call_id":"c","name":"probe","arguments":"{}"}
      ]}
      """#
    let transport = StubHTTPTransport([
      .json(body: body), .json(body: #"{"status":"completed","output_text":"{\"value\":42}"}"#),
    ])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: false, transport: transport, tool: tool) { _ in }
    let answer = try await session.respond(to: "Probe", generating: Double.self)
    #expect(answer.content == 42)
    #expect(tool.calls.withLock { $0 } == 1)
    let replay = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let items = try #require(replay["input"]?.arrayValue)
    #expect(items.compactMap { $0["id"]?.stringValue } == ["note", "a", "b", "fc"])
    let texts = items.filter { $0["role"] == .string("assistant") }
      .compactMap { $0["content"]?[0]?["text"]?.stringValue }.filter { !$0.isEmpty }
    #expect(texts == (hasAnswer ? ["Checking", "12"] : ["Checking"]))
  }

  @Test("A nested error in a Responses completion rejects buffered calls before dispatch")
  func nestedCompletionError() async throws {
    let sse = """
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"c","name":"probe","arguments":"{}"}}

      data: {"type":"response.completed","response":{"type":"error","code":503,"message":"Busy","output":null}}

      """
    let transport = StubHTTPTransport([
      .stream(headers: HTTPHeaders(["x-should-retry": "false"]), chunks: [Data(sse.utf8)]),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: false, transport: transport, tool: tool) { _ in }
    do {
      try await session.respond(to: "Probe")
      Issue.record("Expected the nested provider failure")
    } catch let error as RemoteModelError {
      guard case .serverError(_, _, _, let message) = error else { throw error }
      #expect(error.statusCode == 503)
      #expect(message == "Busy")
      #expect(!error.localizedDescription.contains(message))
    }
    #expect(tool.calls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Completion without output cannot erase a function item's incomplete status")
  func incompleteAddedFunction() async throws {
    let sse = """
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"c","name":"probe","arguments":"{}","status":"incomplete"}}

      data: {"type":"response.completed","response":{"status":"completed"}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: false, transport: transport, tool: tool) { _ in }
    await #expect(throws: RemoteModelError.self) { try await session.respond(to: "Probe") }
    #expect(tool.calls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test(
    "Closing a dedicated transport in the usage callback prevents buffered tool events",
    arguments: [true, false], [true, false],
  )
  func closeBeforeToolEmission(streaming: Bool, gemini: Bool) async throws {
    let result =
      gemini
      ? #"{"status":"requires_action","steps":[{"type":"function_call","id":"call","name":"probe","arguments":{}}],"usage":{"total_input_tokens":20}}"#
      : #"{"status":"completed","output":[{"type":"function_call","call_id":"call","name":"probe","arguments":"{}"}],"usage":{"input_tokens":20}}"#
    let events =
      gemini
      ? """
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call","name":"probe","arguments":{}}}

      data: {"event_type":"interaction.completed","interaction":\(result)}

      """
      : "data: {\"type\":\"response.completed\",\"response\":\(result)}\n\n"
    let payload = streaming ? events : result
    let contentType = streaming ? "text/event-stream" : "application/json"
    let server = try await LoopbackHTTPServer.start { _, connection in
      try? await connection.sendResponse(
        statusCode: 200, headers: [("Content-Type", contentType)], body: Data(payload.utf8),
      )
    }
    defer { server.stop() }
    let (transport, close) = HTTPTransports.makeDedicated()
    defer { close() }
    let usage = Mutex<[Int]>([])
    let observer: TokenUsageObserver = { value in
      usage.withLock { $0.append(value.inputTokens) }
      close()
    }
    let request = LanguageModelExecutorGenerationRequest(
      id: UUID(), transcript: Transcript(entries: [.prompt(.init(segments: [.text(.init(content: "Probe"))]))]),
      enabledTools: [
        .init(name: "probe", description: "Probe", parameters: OptionalProbeTool.Arguments.generationSchema)
      ],
      schema: nil, generationOptions: GenerationOptions(), contextOptions: ContextOptions(), metadata: [:],
    )
    let channel = LanguageModelExecutorGenerationChannel()
    let count = Mutex(0)
    let reader = Task {
      for try await _ in channel { count.withLock { $0 += 1 } }
    }
    await #expect(throws: CancellationError.self) {
      if gemini {
        let endpoint = try RemoteEndpoint.gemini(baseURL: server.baseURL, authentication: .none, transport: transport)
        let model = GeminiInteractionsModel(id: "test", endpoint: endpoint, tokenUsageObserver: observer)
        try await GeminiInteractionsModel.Executor(configuration: model.executorConfiguration)
          .respond(to: request, model: model, streamingInto: channel)
      } else {
        let endpoint = try RemoteEndpoint.openAI(baseURL: server.baseURL, authentication: .none, transport: transport)
        let model = OpenAIResponsesModel(id: "test", endpoint: endpoint, tokenUsageObserver: observer)
        try await OpenAIResponsesModel.Executor(configuration: model.executorConfiguration)
          .respond(to: request, model: model, streamingInto: channel)
      }
    }
    reader.cancel()
    _ = await reader.result
    #expect(usage.withLock { $0 } == [20])
    #expect(count.withLock { $0 } == 0)
  }

  @Test("A Chat sentinel does not complete a pending choice without a finish reason")
  func pendingChatSentinel() async throws {
    let sse = """
      data: {"status":"in_progress","choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"probe","arguments":"{}"}}]},"finish_reason":null}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "openai-chat-basic-stream.sse"),
    ])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: true, transport: transport, tool: tool) { _ in }
    await #expect(throws: RemoteModelError.self) { try await session.respond(to: "Probe") }
    #expect(tool.calls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Null argument seeds can be completed by deltas; reordered final object keys are equivalent")
  func validToolUpdates() async throws {
    let chat = #"""
      data: {"choices":[{"delta":{"tool_calls":[{"id":"a","index":0,"function":{"name":"ping_tool","arguments":null}}]}}]}

      data: {"choices":[{"delta":{"tool_calls":[{"id":"a","index":0,"function":{"arguments":"{\"target\":\"mars\",\"retries\":1}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """#
    let responses = #"""
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"a","name":"ping_tool","arguments":null}}

      data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"target\":\"mars\",\"retries\":1}"}

      data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\"retries\":1,\"target\":\"mars\"}"}

      data: {"type":"response.completed","response":{"status":"completed"}}

      """#
    for (isChat, sse) in [(true, chat), (false, responses)] {
      let transport = StubHTTPTransport([
        .stream(chunks: [Data(sse.utf8)]),
        try .sseFixture(named: isChat ? "openai-chat-basic-stream.sse" : "openai-responses-basic-stream.sse"),
      ])
      let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
      let tool = StaticProbeTool()
      let session =
        isChat
        ? LanguageModelSession(model: OpenAIChatCompletionsModel(id: "test", endpoint: endpoint), tools: [tool])
        : LanguageModelSession(model: OpenAIResponsesModel(id: "test", endpoint: endpoint), tools: [tool])
      try await session.respond(to: "Ping")
      #expect(tool.callCount == 1)
    }
  }

  @Test("A malformed arguments.done frame invalidates earlier valid argument deltas")
  func invalidFinalArguments() async throws {
    let sse = """
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"call","name":"probe"}}

      data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc","delta":"{}"}

      data: {"type":"response.function_call_arguments.done","output_index":0,"item_id":"fc","arguments":null}

      data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":20}}}

      """
    try await assertInvalidOptionalToolCall(.stream(chunks: [Data(sse.utf8)]), chat: false)
  }

  private func probeSession(
    chat: Bool,
    transport: StubHTTPTransport,
    tool: OptionalProbeTool,
    observer: @escaping TokenUsageObserver,
  ) throws -> LanguageModelSession {
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    if chat {
      let model = OpenAIChatCompletionsModel(id: "test", endpoint: endpoint, tokenUsageObserver: observer)
      return LanguageModelSession(model: model, tools: [tool])
    }
    let model = OpenAIResponsesModel(id: "test", endpoint: endpoint, tokenUsageObserver: observer)
    return LanguageModelSession(model: model, tools: [tool])
  }

  private func assertInvalidOptionalToolCall(
    _ reply: StubHTTPResponse,
    chat: Bool,
    expectsWireError: Bool = true,
  ) async throws {
    let transport = StubHTTPTransport([
      reply, try .sseFixture(named: chat ? "openai-chat-basic-stream.sse" : "openai-responses-basic-stream.sse"),
    ])
    let tool = OptionalProbeTool()
    let usage = Mutex<[Int]>([])
    let session = try probeSession(chat: chat, transport: transport, tool: tool) { value in
      usage.withLock { $0.append(value.inputTokens) }
    }
    if expectsWireError {
      do {
        try await session.respond(to: "Probe")
        Issue.record("Expected incompatibleEndpoint for wire-corrupted tool arguments")
      } catch RemoteModelError.incompatibleEndpoint(let status, _, _) {
        #expect(status == 200)
      }
    } else {
      await #expect(throws: GeneratedContent.ParsingError.self) {
        try await session.respond(to: "Probe")
      }
    }
    #expect(tool.calls.withLock { $0 } == 0)
    #expect(usage.withLock { $0 } == [20])
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("A disconnect after a terminal tool-only frame never retries or loses the tool", arguments: [true, false])
  func terminalToolCallBeforeDisconnect(chat: Bool) async throws {
    let chatSSE = """
      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call","function":{"name":"probe"}}]}}]}

      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{}"}}]},"finish_reason":"tool_calls"}]}

      data: {"choices":[],"usage":{"prompt_tokens":20,"completion_tokens":5}}
      """
    let responsesSSE = """
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"call","name":"probe","arguments":""}}

      data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc","delta":"{}"}

      data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":20,"output_tokens":5}}}
      """
    let answer =
      chat
      ? #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":7}}"#
      : #"{"status":"completed","output_text":"ok","usage":{"input_tokens":7}}"#
    let stream = (chat ? chatSSE : responsesSSE) + "\n\n"
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(stream.utf8)], trailingError: URLError(.networkConnectionLost)),
      .json(body: answer),
    ])
    let tool = OptionalProbeTool()
    let usage = Mutex<[Int]>([])
    let session = try probeSession(chat: chat, transport: transport, tool: tool) { value in
      usage.withLock { $0.append(value.inputTokens) }
    }
    let reply = try await session.respond(to: "Probe")
    #expect(reply.content == "ok")
    #expect(tool.calls.withLock { $0 } == 1)
    #expect(usage.withLock { $0 } == [20, 7])
    try #require(transport.recordedRequests.count == 2)
    if !chat {
      let body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
      let call = try #require(body["input"]?.arrayValue?.first { $0["type"] == .string("function_call") })
      #expect(call["id"] == .string("fc"))
      #expect(call["call_id"] == .string("call"))
    }
  }

  @Test(
    "Partial and reordered Responses output retains encrypted reasoning and runs a function only once",
    arguments: [true, false], [true, false],
  )
  func responseBackfillMatchesCallIdentity(hasItemID: Bool, includesReasoning: Bool) async throws {
    let itemID = hasItemID ? #""id":"fc","# : ""
    let call =
      #"{\#(itemID)"type":"function_call","call_id":"call","name":"ping_tool","arguments":"{\"target\":\"mars\"}"}"#
    let tail = includesReasoning ? #",{"id":"rs","type":"reasoning","summary":[]}"# : ""
    let sse = """
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs","type":"reasoning","encrypted_content":"opaque","summary":[]}}

      data: {"type":"response.output_item.done","output_index":1,"item":\(call)}

      data: {"type":"response.completed","response":{"status":"completed","output":[\(call)\(tail)]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    let tool = StaticProbeTool()
    try await LanguageModelSession(model: model, tools: [tool]).respond(to: "Ping mars")
    #expect(tool.callCount == 1)
    try #require(transport.recordedRequests.count == 2)
    let replay = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let input = try #require(replay["input"]?.arrayValue)
    try #require(
      input.compactMap { $0["type"]?.stringValue } == ["message", "reasoning", "function_call", "function_call_output"])
    #expect(input[1]["encrypted_content"] == .string("opaque"))
    #expect(input[2]["call_id"] == .string("call"))
  }

  @Test(
    "A new terminal call and a partial old call preserve earlier reasoning and replay fields",
    arguments: [true, false],
  )
  func backfillWithNewCall(newFirst: Bool) async throws {
    let partial = #"{"type":"function_call","id":"fc_a"}"#
    let new = #"{"type":"function_call","id":"fc_b","call_id":"b","name":"probe","arguments":"{}"}"#
    let output = newFirst ? "\(new),\(partial)" : "\(partial),\(new)"
    let sse = """
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs","type":"reasoning","encrypted_content":"opaque","summary":[]}}

      data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","id":"fc_a","call_id":"a","name":"probe","arguments":"{}"}}

      data: {"type":"response.completed","response":{"status":"completed","output":[\(output)]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let tool = OptionalProbeTool()
    try await probeSession(chat: false, transport: transport, tool: tool) { _ in }.respond(to: "Probe")
    #expect(tool.calls.withLock { $0 } == 2)
    try #require(transport.recordedRequests.count == 2)
    let replay = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let input = try #require(replay["input"]?.arrayValue)
    #expect(input.contains { $0["encrypted_content"] == .string("opaque") })
    let calls = input.filter { $0["type"] == .string("function_call") }
    #expect(calls.compactMap { $0["call_id"]?.stringValue } == ["a", "b"])
    #expect(calls.allSatisfy { $0["arguments"] == .string("{}") && $0["name"] == .string("probe") })
  }

  @Test("Terminal reasoning remains before existing reasoning and calls", arguments: ["none", "repeated", "omitted"])
  func terminalReasoningBeforeCall(_ prior: String) async throws {
    let hasSecond = prior != "none"
    let call = #"{"type":"function_call","id":"fc_a","call_id":"a","name":"probe","arguments":"{}"}"#
    let second = #"{"id":"rs2","type":"reasoning","encrypted_content":"second","summary":[]}"#
    let earlier =
      hasSecond ? #"data: {"type":"response.output_item.done","output_index":1,"item":\#(second)}"# + "\n\n" : ""
    let sse = """
      \(earlier)data: {"type":"response.output_item.done","output_index":\(hasSecond ? 2 : 0),"item":\(call)}

      data: {"type":"response.completed","response":{"status":"completed","output":[{"id":"rs","type":"reasoning","encrypted_content":"opaque","summary":[]},\(prior == "repeated" ? second + "," : "")\(call)]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: false, transport: transport, tool: tool) { _ in }
    try await session.respond(to: "Probe")
    #expect(tool.calls.withLock { $0 } == 1)
    try #require(transport.recordedRequests.count == 2)
    let body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let input = try #require(body["input"]?.arrayValue)
    let expected = hasSecond ? ["rs", "rs2", "fc_a"] : ["rs", "fc_a"]
    #expect(input.compactMap { $0["id"]?.stringValue } == expected)
    #expect(input.last?["type"] == .string("function_call_output"))
  }

  @Test(
    "A guided tool round replays supplemental calls, commentary and encrypted reasoning in wire order",
    arguments: [
      ([0: "f"], ["x", "note", "f"], ["x", "note", "f"]),
      ([0: "a", 2: "b", 4: "f"], ["x", "y", "f"], ["a", "x", "b", "y", "f"]),
      ([2: "note"], ["g", "y", "note"], ["g", "y", "note"]),
      ([0: "a", 2: "b", 4: "f"], ["a", "g", "b", "y", "f"], ["a", "g", "b", "y", "f"]),
      ([0: "note", 3: "f"], ["f", "g", "y", "note"], ["note", "g", "y", "f"]),
      ([0: "note", 1: "y"], ["y", "f", "note"], ["note", "y", "f"]),
      ([0: "note", 3: "y"], ["y", "f", "note"], ["note", "y", "f"]),
      ([0: "note", 1: "y", 2: "f"], ["y", "x", "note"], ["note", "y", "x", "f"]),
    ],
  )
  func supplementalToolReplay(_ scenario: ([Int: String], [String], [String])) async throws {
    let (streamed, terminal, expected) = scenario
    func item(_ id: String) -> String {
      switch id {
      case "f", "g":
        #"{"type":"function_call","id":"\#(id)","call_id":"call_\#(id)","name":"probe","arguments":"{}"}"#
      case "note":
        #"{"type":"message","phase":"commentary","id":"note","content":[{"type":"output_text","text":"Checking"}]}"#
      default:
        #"{"type":"reasoning","id":"\#(id)","encrypted_content":"opaque-\#(id)","summary":[]}"#
      }
    }
    var sse = streamed.sorted(by: { $0.key < $1.key }).map { index, id in
      #"data: {"type":"response.output_item.done","output_index":\#(index),"item":\#(item(id))}"# + "\n\n"
    }.joined()
    let output = terminal.map(item).joined(separator: ",")
    sse += #"data: {"type":"response.completed","response":{"status":"completed","output":[\#(output)]}}"# + "\n\n"
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), .json(body: #"{"status":"completed","output_text":"{\"value\":12}"}"#),
    ])
    let tool = OptionalProbeTool()
    let session = try probeSession(chat: false, transport: transport, tool: tool) { _ in }
    let result = try await session.respond(to: "Probe", generating: Double.self)
    #expect(result.content == 12)
    let callCount = expected.count { $0 == "f" || $0 == "g" }
    #expect(tool.calls.withLock { $0 } == callCount)
    try #require(transport.recordedRequests.count == 2)
    let next = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let input = try #require(next["input"]?.arrayValue)
    #expect(input.compactMap { $0["id"]?.stringValue } == expected)
    let reasoning = expected.filter { !["f", "g", "note"].contains($0) }
    #expect(input.compactMap { $0["encrypted_content"]?.stringValue } == reasoning.map { "opaque-\($0)" })
    #expect(input.suffix(callCount).allSatisfy { $0["type"] == .string("function_call_output") })
  }

  @Test(
    "Malformed tool JSON throws ParsingError while conflicting wire done arguments throw incompatibleEndpoint"
  )
  func corruptedStreamedToolArgumentsFailImmediately() async throws {
    let corruptedChatSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_bad","type":"function","function":{"name":"ping_tool","arguments":"{\\"target\\":\\"unterminated"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let chatTransport = StubHTTPTransport([.stream(chunks: [Data(corruptedChatSSE.utf8)])])
    let chatModel = OpenAIChatCompletionsModel(
      id: "broken-stream-chat",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
        authentication: .apiKey("sk-test"),
        transport: chatTransport,
      ),
    )
    do {
      try await LanguageModelSession(model: chatModel, tools: [StaticProbeTool()]).respond(to: "Ping mars")
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains("unterminated"))
      #expect(!error.debugDescription.contains("ping_tool"))
      #expect(!error.debugDescription.contains("call_bad"))
      #expect(!error.debugDescription.contains("unterminated"))
      #expect(chatTransport.recordedRequests.count == 1)
    }

    let conflictingRespSSE = """
      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1","type":"function_call","call_id":"call_r1","name":"ping_tool","arguments":""}}

      event: response.function_call_arguments.delta
      data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc_1","delta":"{\\"target\\":\\"earth\\"}"}

      event: response.function_call_arguments.done
      data: {"type":"response.function_call_arguments.done","output_index":0,"item_id":"fc_1","call_id":"call_r1","name":"ping_tool","arguments":"{\\"target\\":\\"corrupted\\"}"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_bad","status":"completed"}}

      data: [DONE]

      """
    let respTransport = StubHTTPTransport([.stream(chunks: [Data(conflictingRespSSE.utf8)])])
    let respModel = OpenAIResponsesModel(
      id: "broken-stream-resp",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
        authentication: .apiKey("sk-test"),
        transport: respTransport,
      ),
    )
    do {
      try await LanguageModelSession(model: respModel, tools: [StaticProbeTool()]).respond(to: "Ping earth")
      Issue.record("Expected RemoteModelError.incompatibleEndpoint(200)")
    } catch let error as RemoteModelError {
      if case .incompatibleEndpoint(let status, _, let message) = error {
        #expect(status == 200)
        #expect(!message.contains("ping_tool"))
        #expect(!message.contains("call_r1"))
        #expect(!message.contains("corrupted"))
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
      }
      #expect(respTransport.recordedRequests.count == 1)
    }

    // Blank/whitespace tool names fail as wire corruption and non-200 unary non-JSON preserves the HTTP status.
    for chat in [true, false] {
      let blankNameJSON =
        chat
        ? #"{"choices":[{"message":{"tool_calls":[{"id":"call_ws","type":"function","function":{"name":"   ","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#
        : #"{"status":"completed","output":[{"type":"function_call","id":"fc","call_id":"call_ws","name":"   ","arguments":"{}"}]}"#
      let wsTransport = StubHTTPTransport([.json(statusCode: 200, body: blankNameJSON)])
      let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: wsTransport)
      let session =
        chat
        ? LanguageModelSession(
          model: OpenAIChatCompletionsModel(id: "test", endpoint: endpoint), tools: [StaticProbeTool()],
        )
        : LanguageModelSession(
          model: OpenAIResponsesModel(id: "test", endpoint: endpoint), tools: [StaticProbeTool()],
        )
      do {
        try await session.respond(to: "Ping")
        Issue.record("Expected incompatibleEndpoint for whitespace tool name")
      } catch RemoteModelError.incompatibleEndpoint(let status, _, _) {
        #expect(status == 200)
      }

      let badUnaryTransport = StubHTTPTransport([.json(statusCode: 201, body: "[1, 2]")])
      let badEndpoint = RemoteEndpoint.openAI(authentication: .none, transport: badUnaryTransport)
      let badSession =
        chat
        ? LanguageModelSession(model: OpenAIChatCompletionsModel(id: "test", endpoint: badEndpoint))
        : LanguageModelSession(model: OpenAIResponsesModel(id: "test", endpoint: badEndpoint))
      do {
        try await badSession.respond(to: "Hi")
        Issue.record("Expected incompatibleEndpoint(201)")
      } catch RemoteModelError.incompatibleEndpoint(let status, _, _) {
        #expect(status == 201)
      }
    }
  }

  @Test("Responses streams reasoning immediately even when tools are active (no deferred buffering)")
  func responsesStreamsReasoningImmediatelyWithActiveTools() async throws {
    let interruptedReasoningSSE =
      "event: response.output_item.added\n"
      + #"data: {"type":"response.output_item.added","output_index":0,"item":{"id":"rs_imm","type":"reasoning","summary":[]}}"#
      + "\n\n"
      + "event: response.reasoning_summary_text.delta\n"
      + #"data: {"type":"response.reasoning_summary_text.delta","output_index":0,"item_id":"rs_imm","delta":"Immediate thought"}"#
      + "\n\n"
    let recoverySSE = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"msg_rec","type":"message","role":"assistant","content":[{"type":"output_text","text":"Should not retry"}]}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_rec","status":"completed"}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(interruptedReasoningSSE.utf8)], trailingError: URLError(.networkConnectionLost)),
      .stream(chunks: [Data(recoverySSE.utf8)]),
    ])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        authentication: .apiKey("sk-test"),
        transport: transport,
      ),
      options: .init(execution: .init(retryPolicy: .init(maxRetries: 2))),
    )
    let session = LanguageModelSession(model: model, tools: [StaticProbeTool()])
    do {
      try await session.respond(to: "Think directly")
      Issue.record("Expected transport failure without retry after immediate reasoning commit")
    } catch is RemoteModelError {
      #expect(transport.recordedRequests.count == 1)
    }
  }

  @Test(
    "Non-strict output preserves optional fields and local validation without changing strict tools",
    arguments: [true, false], [OpenAIConstraintEncoding.keywords, .descriptionHints],
  )
  func nonStrictOutput(chat: Bool, constraints: OpenAIConstraintEncoding) async throws {
    let replies = try [#"{"target":"mars"}"#, #"{"target":"mars","retries":99}"#].map { text in
      let content = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
      return StubHTTPResponse.json(
        body: chat
          ? #"{"choices":[{"message":{"content":\#(content)},"finish_reason":"stop"}]}"#
          : #"{"status":"completed","output_text":\#(content)}"#
      )
    }
    let transport = StubHTTPTransport(replies)
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let output = OpenAIStructuredOutput.jsonSchema(.init(strict: false, constraintEncoding: constraints))
    let session =
      chat
      ? LanguageModelSession(
        model: OpenAIChatCompletionsModel(id: "test", endpoint: endpoint, options: .init(structuredOutput: output)),
        tools: [StaticProbeTool()],
      )
      : LanguageModelSession(
        model: OpenAIResponsesModel(id: "test", endpoint: endpoint, options: .init(structuredOutput: output)),
        tools: [StaticProbeTool()],
      )
    let answer = try await session.respond(to: "Ping", generating: StaticProbeTool.Arguments.self)
    #expect(answer.content.retries == nil)
    let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
    let format = try #require(chat ? body["response_format"] : body["text"]?["format"])
    #expect(format["type"] == .string("json_schema"))
    let wrapper = try #require(chat ? format["json_schema"] : format)
    #expect(wrapper["strict"] == .bool(false))
    #expect(wrapper["schema"]?["required"] == .array([.string("target")]))
    let retries = try #require(wrapper["schema"]?["properties"]?["retries"])
    #expect(retries["type"] == .string("integer"))
    #expect(retries["minimum"] == (constraints == .keywords ? .integer(1) : nil))
    let description = try #require(retries["description"]?.stringValue)
    #expect(description.contains("Minimum value: 1.") == (constraints == .descriptionHints))

    let tool = try #require(chat ? body["tools"]?[0]?["function"] : body["tools"]?[0])
    #expect(tool["strict"] == .bool(true))
    #expect(tool["parameters"]?["required"] == .array([.string("target"), .string("retries")]))
    #expect(tool["parameters"]?["properties"]?["retries"]?["minimum"] == .integer(1))
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await session.respond(to: "Again", generating: StaticProbeTool.Arguments.self)
    }
  }

  @Test(
    "JSON object prompts keep constraint keywords regardless of strict tool encoding",
    arguments: [OpenAIConstraintEncoding.keywords, .descriptionHints],
  )
  func jsonObjectAndToolConstraints(_ toolConstraints: OpenAIConstraintEncoding) async throws {
    let baseURL = try #require(URL(string: "https://proxy.example.com/v1"))
    let chatBadToolSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_oob_chat","type":"function","function":{"name":"ping_tool","arguments":"{\\"target\\":\\"mars\\",\\"retries\\":99}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let respBadToolSSE = """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"fc_oob","type":"function_call","call_id":"call_oob_resp","name":"ping_tool","arguments":"{\\"target\\":\\"venus\\",\\"retries\\":99}"}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_oob","status":"completed"}}

      data: [DONE]

      """

    let tools = OpenAIToolOptions(schema: .init(constraintEncoding: toolConstraints))
    for chat in [true, false] {
      let tool = StaticProbeTool()
      let events = chat ? chatBadToolSSE : respBadToolSSE
      let transport = StubHTTPTransport([.stream(chunks: [Data(events.utf8)])])
      let endpoint = try RemoteEndpoint.openAI(baseURL: baseURL, authentication: .none, transport: transport)
      let session =
        chat
        ? LanguageModelSession(
          model: OpenAIChatCompletionsModel(
            id: "test", endpoint: endpoint, options: .init(structuredOutput: .jsonObject, tools: tools),
          ),
          tools: [tool],
        )
        : LanguageModelSession(
          model: OpenAIResponsesModel(
            id: "test", endpoint: endpoint, options: .init(structuredOutput: .jsonObject, tools: tools),
          ),
          tools: [tool],
        )
      do {
        try await session.respond(to: "Ping", generating: StaticGuidedOutput.self)
        Issue.record("Expected invalid tool arguments to fail before invocation")
      } catch let error as GeneratedContent.ParsingError {
        #expect(error.rawContent.contains("99"))
        #expect(error.debugDescription.contains("retries"))
      }
      #expect(tool.callCount == 0)
      let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
      let instructions = try #require((chat ? body["messages"]?[0]?["content"] : body["instructions"])?.stringValue)
      #expect(instructions.contains(#""minimum":1"#))
      #expect(!instructions.contains("Minimum value: 1."))
      let definition = try #require(chat ? body["tools"]?[0]?["function"] : body["tools"]?[0])
      #expect(definition["strict"] == .bool(true))
      let parameters = try #require(definition["parameters"])
      #expect(parameters["required"] == .array([.string("target"), .string("retries")]))
      let retries = try #require(parameters["properties"]?["retries"])
      #expect(retries["type"] == .array([.string("integer"), .string("null")]))
      #expect(retries["minimum"] == (toolConstraints == .keywords ? .integer(1) : nil))
      let description = try #require(retries["description"]?.stringValue)
      #expect(description.contains("Minimum value: 1.") == (toolConstraints == .descriptionHints))
    }
  }

  @Test(
    "OpenAI tool description hints still reject out-of-range or lossy IDs before invocation",
    arguments: [
      "9007199254740992", "9007199254740993", "9007199254740993.0", "9007199254740993e0",
      "9007199254740993.00000000000000000000000000000000000000001",
    ],
  )
  func openAIToolValidationPreservesLargeIntegerPrecision(id: String) async throws {
    let badLargeIntSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_big","type":"function","function":{"name":"large_int_tool","arguments":"{\\"id\\":\(id)}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let tool = LargeIntTool()
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(badLargeIntSSE.utf8)]), try .sseFixture(named: "openai-chat-basic-stream.sse"),
    ])
    let model = OpenAIChatCompletionsModel(
      id: "compat-chat",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
        authentication: .apiKey("sk-test"),
        transport: transport,
      ),
      options: .init(tools: .init(schema: .init(constraintEncoding: .descriptionHints))),
    )
    do {
      try await LanguageModelSession(model: model, tools: [tool]).respond(to: "Run tool")
      Issue.record("Expected GeneratedContent.ParsingError for \(id)")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains(id))
      #expect(error.debugDescription.contains("id"))
    }
    #expect(tool.receivedIDs.withLock { $0.isEmpty })
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Exactly representable integers above 2^53 survive tool and structured output delivery")
  func exactLargeIDDelivery() async throws {
    let tool = LargeIntTool()
    let call =
      #"{"type":"function_call","call_id":"c","name":"large_int_tool","arguments":"{\"id\":9.007199254740994e15}"}"#
    let transport = StubHTTPTransport([
      .json(body: #"{"status":"completed","output":[\#(call)]}"#),
      .json(body: #"{"status":"completed","output_text":"{\"id\":9007199254740994}"}"#),
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    let session = LanguageModelSession(model: model, tools: [tool])
    let response = try await session.respond(to: "Get ID", generating: LargeIntTool.Arguments.self)
    #expect(tool.receivedIDs.withLock { $0 } == [9_007_199_254_740_994])
    #expect(response.content.id == 9_007_199_254_740_994)
  }

  @Test("Structured output rejects integers that GeneratedContent would round")
  func inexactStructuredID() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"status":"completed","output_text":"{\"id\":9007199254740993}"}"#)
    ])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
    )
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await LanguageModelSession(model: model).respond(to: "Get ID", generating: LargeIntTool.Arguments.self)
    }
  }
}
