import Foundation
import FoundationModels
import Synchronization
import Testing
// Verifies single-import public API ergonomics for all OpenAI public types without `@testable`.
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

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

private final class LargeIntTool: Tool, Sendable {
  let name = "large_int_tool"
  let description = "Accepts a large bounded integer."
  private let count = Mutex<Int>(0)
  var callCount: Int { count.withLock { $0 } }

  @Generable
  struct Arguments {
    @Guide(description: "Bounded ID", .range(9_007_199_254_740_993...9_007_199_254_740_995))
    var id: Int
  }

  func call(arguments: Arguments) async throws -> String {
    count.withLock { $0 += 1 }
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
  @Test("HTTP 400 parameter and schema rejections propagate immediately without automatic stripping or fallback")
  func http400NeverAutoStripsOrFallsBack() async throws {
    let chatTransport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Unsupported parameter: max_completion_tokens"}}"#)
    ])
    let chatModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      modelID: "strict-chat",
      authentication: .apiKey("sk-strict"),
      transport: chatTransport,
    )
    do {
      _ = try await LanguageModelSession(model: chatModel).respond(
        to: "Hi",
        options: GenerationOptions(maximumResponseTokens: 64),
      )
      Issue.record("Expected failure without automatic retry")
    } catch is RemoteModelError {
      #expect(chatTransport.recordedRequests.count == 1)
    }

    let respTransport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Unknown parameter: include encrypted_content"}}"#)
    ])
    let respModel = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      modelID: "strict-resp",
      authentication: .apiKey("sk-strict"),
      transport: respTransport,
    )
    do {
      _ = try await LanguageModelSession(model: respModel).respond(to: "Hi")
      Issue.record("Expected failure without automatic retry")
    } catch is RemoteModelError {
      #expect(respTransport.recordedRequests.count == 1)
    }
  }

  @Test("Chat Completions static options configure max_tokens, stream_options, non-strict tools, and portable schemas")
  func chatStaticOptionsConfigureWirePayload() async throws {
    let okSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"{\\"label\\":\\"ok\\",\\"count\\":3}"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(okSSE.utf8)])])
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
      modelID: "compat-chat",
      authentication: .apiKeyProvider { "sk-lazy-key" },
      options: OpenAIChatCompletionsOptions(
        schemaEncoding: .portable,
        usesStrictToolSchemas: false,
        usesLegacyMaxTokens: true,
        includesStreamUsage: false,
        parallelToolCalls: false,
      ),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [StaticProbeTool()])
    let response = try await session.respond(
      to: "Produce item",
      generating: StaticGuidedOutput.self,
      options: GenerationOptions(temperature: 0.7, maximumResponseTokens: 256, toolCallingMode: .required),
    )
    #expect(response.content.label == "ok")
    #expect(response.content.count == 3)
    #expect(transport.recordedRequests.count == 1)

    let body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    #expect(body["temperature"] == .double(0.7))
    #expect(body["max_completion_tokens"] == nil)
    #expect(body["max_tokens"] == .integer(256))
    #expect(body["stream"] == .bool(true))
    #expect(body["stream_options"] == nil)
    #expect(body["parallel_tool_calls"] == .bool(false))
    #expect(body["tool_choice"] == .string("required"))

    // Both output schema and tool parameter schema follow `.portable` (13-keyword subset, no `minimum`/`maximum`).
    let outputSchema = try #require(body["response_format"]?["json_schema"]?["schema"]?.objectValue)
    #expect(outputSchema["properties"]?["count"]?["minimum"] == nil)
    #expect(outputSchema["properties"]?["count"]?["description"]?.stringValue?.contains("1") == true)

    let toolsArr = try #require(body["tools"]?.arrayValue)
    #expect(toolsArr[0]["function"]?["strict"] == nil)
    let toolParams = try #require(toolsArr[0]["function"]?["parameters"]?.objectValue)
    #expect(toolParams["properties"]?["retries"]?["minimum"] == nil)
    #expect(toolParams["properties"]?["retries"]?["description"]?.stringValue?.contains("1") == true)
  }

  @Test(
    "Responses static options configure includesEncryptedReasoning, replaysItemIDs, non-strict tools, and portable schemas"
  )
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
      baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
      modelID: "compat-responses",
      authentication: .header(name: "api-key", valueProvider: { "azure-style-key" }),
      options: OpenAIResponsesOptions(
        includesEncryptedReasoning: false,
        replaysItemIDs: false,
        schemaEncoding: .portable,
        usesStrictToolSchemas: false,
      ),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [StaticProbeTool()])
    let result = try await session.respond(to: "Ping venus", generating: StaticGuidedOutput.self)
    #expect(result.content.label == "venus")
    #expect(result.content.count == 2)
    #expect(transport.recordedRequests.count == 2)

    #expect(transport.recordedRequests[0].headers["api-key"] == "azure-style-key")
    #expect(transport.recordedRequests[0].headers["Authorization"] == nil)

    let req1 = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    #expect(req1["include"] == nil)
    #expect(req1["stream"] == .bool(true))
    #expect(req1["text"]?["format"]?["schema"]?["properties"]?["count"]?["minimum"] == nil)
    let toolObj = try #require(req1["tools"]?.arrayValue?.first?.objectValue)
    #expect(toolObj["strict"] == .bool(false))
    #expect(toolObj["parameters"]?["properties"]?["retries"]?["minimum"] == nil)

    // Replayed `function_call` item strips server-assigned `"id"` when `replaysItemIDs == false`.
    let req2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    let fcItem = try #require(
      req2["input"]?.arrayValue?.first(where: { $0["type"] == .string("function_call") })?.objectValue
    )
    #expect(fcItem["id"] == nil)
    #expect(fcItem["call_id"] == .string("call_r1"))
  }

  @Test("Corrupted streamed tool arguments fail immediately with incompatibleEndpoint(200) and zero retries")
  func corruptedStreamedToolArgumentsFailImmediately() async throws {
    let corruptedChatSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_bad","type":"function","function":{"name":"ping_tool","arguments":"{\\"target\\":\\"unterminated"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let chatTransport = StubHTTPTransport([.stream(chunks: [Data(corruptedChatSSE.utf8)])])
    let chatModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
      modelID: "broken-stream-chat",
      authentication: .apiKey("sk-test"),
      transport: chatTransport,
    )
    do {
      _ = try await LanguageModelSession(model: chatModel, tools: [StaticProbeTool()]).respond(to: "Ping mars")
      Issue.record("Expected RemoteModelError.incompatibleEndpoint(200)")
    } catch let error as RemoteModelError {
      if case .incompatibleEndpoint(let status, _, _) = error {
        #expect(status == 200)
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
      }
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
      baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
      modelID: "broken-stream-resp",
      authentication: .apiKey("sk-test"),
      transport: respTransport,
    )
    do {
      _ = try await LanguageModelSession(model: respModel, tools: [StaticProbeTool()]).respond(to: "Ping earth")
      Issue.record("Expected RemoteModelError.incompatibleEndpoint(200)")
    } catch let error as RemoteModelError {
      if case .incompatibleEndpoint(let status, _, _) = error {
        #expect(status == 200)
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
      }
      #expect(respTransport.recordedRequests.count == 1)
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
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0)),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [StaticProbeTool()])
    do {
      _ = try await session.respond(to: "Think directly")
      Issue.record("Expected transport failure without retry after immediate reasoning commit")
    } catch is RemoteModelError {
      #expect(transport.recordedRequests.count == 1)
    }
  }

  @Test(
    "OpenAI .jsonObject encodes tool parameter schemas as portableSchema and both .portable/.jsonObject reject out-of-range tool arguments"
  )
  func openAIJSONObjectToolSchemasAndClientSideToolGuideValidation() async throws {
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

    for encoding in [OpenAISchemaEncoding.portable, .jsonObject] {
      // Chat Completions: tool schema uses portableSchema AND out-of-range tool call fails before invoking tool.
      let chatTool = StaticProbeTool()
      let chatTransport = StubHTTPTransport([.stream(chunks: [Data(chatBadToolSSE.utf8)])])
      let chatModel = OpenAIChatCompletionsModel(
        baseURL: baseURL,
        modelID: "compat-chat",
        authentication: .apiKey("sk-test"),
        options: .init(schemaEncoding: encoding),
        transport: chatTransport,
      )
      do {
        _ = try await LanguageModelSession(model: chatModel, tools: [chatTool]).respond(to: "Ping mars")
        Issue.record("Expected GeneratedContent.ParsingError for Chat Completions \(encoding)")
      } catch let error as GeneratedContent.ParsingError {
        #expect(error.rawContent.contains("99"))
        #expect(error.debugDescription.contains("retries"))
      }
      #expect(chatTool.callCount == 0)
      let chatBody = try JSONObject.parse(try #require(chatTransport.recordedRequests[0].body))
      let chatToolParams = try #require(chatBody["tools"]?[0]?["function"]?["parameters"]?.objectValue)
      #expect(chatToolParams["properties"]?["retries"]?["minimum"] == nil)
      #expect(chatToolParams["properties"]?["retries"]?["description"]?.stringValue?.contains("1") == true)

      // Responses API: tool schema uses portableSchema AND out-of-range tool call fails before invoking tool.
      let respTool = StaticProbeTool()
      let respTransport = StubHTTPTransport([.stream(chunks: [Data(respBadToolSSE.utf8)])])
      let respModel = OpenAIResponsesModel(
        baseURL: baseURL,
        modelID: "compat-resp",
        authentication: .apiKey("sk-test"),
        options: .init(schemaEncoding: encoding),
        transport: respTransport,
      )
      do {
        _ = try await LanguageModelSession(model: respModel, tools: [respTool]).respond(to: "Ping venus")
        Issue.record("Expected GeneratedContent.ParsingError for Responses \(encoding)")
      } catch let error as GeneratedContent.ParsingError {
        #expect(error.rawContent.contains("99"))
        #expect(error.debugDescription.contains("retries"))
      }
      #expect(respTool.callCount == 0)
      let respBody = try JSONObject.parse(try #require(respTransport.recordedRequests[0].body))
      let respToolParams = try #require(respBody["tools"]?[0]?["parameters"]?.objectValue)
      #expect(respToolParams["properties"]?["retries"]?["minimum"] == nil)
      #expect(respToolParams["properties"]?["retries"]?["description"]?.stringValue?.contains("1") == true)
    }
  }

  @Test("OpenAI portable tool validation rejects large integer below 2^53+1 bound without invoking tool")
  func openAIPortableToolValidationPreservesLargeIntegerPrecision() async throws {
    let badLargeIntSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_big","type":"function","function":{"name":"large_int_tool","arguments":"{\\"id\\":9007199254740992}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let tool = LargeIntTool()
    let transport = StubHTTPTransport([.stream(chunks: [Data(badLargeIntSSE.utf8)])])
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://proxy.example.com/v1")),
      modelID: "compat-chat",
      authentication: .apiKey("sk-test"),
      options: .init(schemaEncoding: .portable),
      transport: transport,
    )
    do {
      _ = try await LanguageModelSession(model: model, tools: [tool]).respond(to: "Run tool")
      Issue.record("Expected GeneratedContent.ParsingError for 9007199254740992 < 9007199254740993")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains("9007199254740992"))
      #expect(error.debugDescription.contains("id"))
    }
    #expect(tool.callCount == 0)
  }
}
