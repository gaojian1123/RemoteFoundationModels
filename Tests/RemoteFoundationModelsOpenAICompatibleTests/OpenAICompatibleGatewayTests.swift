import CoreGraphics
import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Generable
private struct GatewayScore {
  @Guide(description: "Score from 1 to 10", .range(1...10))
  var score: Int
}

private struct BoundedLookupTool: Tool {
  let name = "lookup_bounded"
  let description = "Look up bounded item."

  @Generable
  struct Arguments {
    @Guide(description: "Quantity from 1 to 5", .range(1...5))
    var quantity: Int
  }

  func call(arguments: Arguments) async throws -> String {
    "{\"quantity\":\(arguments.quantity)}"
  }
}

private final class OptionalBoundedTool: Tool, Sendable {
  let name = "ping_tool"
  let description = "Ping a target with optional bounded retries."
  let callCount = Mutex<Int>(0)

  @Generable
  struct Arguments {
    @Guide(description: "Target name")
    var target: String

    @Guide(description: "Retry count", .range(1...5))
    var retries: Int?
  }

  func call(arguments: Arguments) async throws -> String {
    callCount.withLock { $0 += 1 }
    return "{\"ok\":true,\"target\":\"\(arguments.target)\"}"
  }
}

private final class CompatibleLargeIntTool: Tool, Sendable {
  let name = "large_int_tool"
  let description = "Look up an integer record."
  let receivedIDs = Mutex<[Int]>([])

  @Generable
  struct Arguments {
    @Guide(description: "Bounded ID", .range(9_007_199_254_740_993...9_007_199_254_740_995))
    var id: Int
  }

  func call(arguments: Arguments) async throws -> String {
    receivedIDs.withLock { $0.append(arguments.id) }
    return "{\"id\":\(arguments.id)}"
  }
}

@Generable
private struct GatewayEnvelopeEntry {
  var value: String
  @Guide(description: "Quantity", .range(1...5))
  var count: Int
}

@Suite("OpenAICompatible generic gateway hooks")
struct OpenAICompatibleGatewayTests {
  @Test("compatibleChatModel applies descriptionHints and still enforces local schema validation")
  func chatDescriptionHintsAndLocalValidation() async throws {
    let validBody =
      #"{"choices":[{"message":{"content":"{\"score\":7}"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":4,"total_tokens":14}}"#
    let invalidBody =
      #"{"choices":[{"message":{"content":"{\"score\":99}"},"finish_reason":"stop"}],"usage":{"prompt_tokens":11,"completion_tokens":5,"total_tokens":16}}"#
    let transport = StubHTTPTransport([.json(body: validBody), .json(body: invalidBody)])
    let observedUsage = Mutex<[RemoteTokenUsage]>([])

    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: transport,
    )
    let model = endpoint.compatibleChatModel(id: "local-qwen") {
      $0.tools.schema.strict = false
      $0.compatible.schema.outputConstraintEncoding = .descriptionHints
      $0.compatible.schema.toolConstraintEncoding = .descriptionHints
      $0.tokenUsageObserver = { usage in
        observedUsage.withLock { $0.append(usage) }
      }
    }

    let session = LanguageModelSession(model: model, tools: [BoundedLookupTool()])
    let response = try await session.respond(to: "Rate this", generating: GatewayScore.self)
    #expect(response.content.score == 7)

    let reqBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let outputScoreProp = try #require(
      reqBody["response_format"]?["json_schema"]?["schema"]?["properties"]?["score"]?.objectValue)
    #expect(outputScoreProp["minimum"] == nil)
    #expect(outputScoreProp["maximum"] == nil)
    #expect(outputScoreProp["description"]?.stringValue?.contains("1") == true)
    #expect(outputScoreProp["description"]?.stringValue?.contains("10") == true)

    let toolFn = try #require(reqBody["tools"]?[0]?["function"]?.objectValue)
    #expect(toolFn["strict"] == nil)
    let toolQtyProp = try #require(toolFn["parameters"]?["properties"]?["quantity"]?.objectValue)
    #expect(toolQtyProp["minimum"] == nil)
    #expect(toolQtyProp["maximum"] == nil)
    #expect(toolQtyProp["description"]?.stringValue?.contains("5") == true)

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await session.respond(to: "Out of range", generating: GatewayScore.self)
    }
    let usages = observedUsage.withLock { $0 }
    #expect(usages.count == 2)
    #expect(usages[1].inputTokens == 11)
    #expect(usages[1].outputTokens == 5)
  }

  @Test("compatibleChatModel supports wrapsNonObjectRoots: false with bare strict scalar/array roots")
  func chatBareNonObjectRoots() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"choices":[{"message":{"content":"[\"alpha\",\"beta\"]"},"finish_reason":"stop"}]}"#)
    ])
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: transport,
    )
    let model = endpoint.compatibleChatModel(id: "bare-root-gateway") {
      $0.compatible.schema.wrapsNonObjectRoots = false
    }

    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "List two tags", generating: [String].self)
    #expect(response.content == ["alpha", "beta"])

    let reqBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let wireSchema = try #require(reqBody["response_format"]?["json_schema"]?["schema"]?.objectValue)
    #expect(wireSchema["type"] == .string("array"))
    #expect(wireSchema["properties"] == nil)
  }

  @Test(
    "compatibleResponsesModel applies descriptionHints and wrapsNonObjectRoots: false while keeping local validation")
  func responsesSchemaPolicyAndLocalValidation() async throws {
    let validSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"42"}]}],"usage":{"input_tokens":8,"output_tokens":2,"total_tokens":10}}}

      """
    let invalidToolSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_2","status":"completed","output":[{"type":"function_call","id":"fc_1","call_id":"call_1","name":"lookup_bounded","arguments":"{\\"quantity\\":99}"}],"usage":{"input_tokens":9,"output_tokens":3,"total_tokens":12}}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(validSSE.utf8)]),
      .stream(chunks: [Data(invalidToolSSE.utf8)]),
    ])
    let observedUsage = Mutex<[RemoteTokenUsage]>([])

    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: transport,
    )
    let model = endpoint.compatibleResponsesModel(id: "meta-llama-4") {
      $0.tools.schema.strict = false
      $0.compatible.schema.outputConstraintEncoding = .descriptionHints
      $0.compatible.schema.toolConstraintEncoding = .descriptionHints
      $0.compatible.schema.wrapsNonObjectRoots = false
      $0.tokenUsageObserver = { usage in
        observedUsage.withLock { $0.append(usage) }
      }
    }

    let session = LanguageModelSession(model: model, tools: [BoundedLookupTool()])
    let answer = try await session.respond(to: "Answer", generating: Int.self)
    #expect(answer.content == 42)

    let reqBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let formatSchema = try #require(reqBody["text"]?["format"]?["schema"]?.objectValue)
    #expect(formatSchema["type"] == .string("integer"))
    #expect(formatSchema["properties"] == nil)

    let toolObj = try #require(reqBody["tools"]?[0]?.objectValue)
    #expect(toolObj["strict"] == .bool(false))
    let qtyProp = try #require(toolObj["parameters"]?["properties"]?["quantity"]?.objectValue)
    #expect(qtyProp["minimum"] == nil)
    #expect(qtyProp["maximum"] == nil)
    #expect(qtyProp["description"]?.stringValue?.contains("5") == true)

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await session.respond(to: "Call tool out of range")
    }
    let usages = observedUsage.withLock { $0 }
    #expect(usages.count == 2)
    #expect(usages[1].inputTokens == 9)
  }

  @Test("compatibleChatModel prepares legacy max_tokens, omits stream_options, and preserves attachments")
  func chatPrepareRequestVariationsAndAttachments() async throws {
    let sse = """
      data: {"choices":[{"index":0,"delta":{"content":"Seen image."},"finish_reason":"stop"}],"usage":{"prompt_tokens":20,"completion_tokens":3,"total_tokens":23}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
    let observedUsage = Mutex<[RemoteTokenUsage]>([])

    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: transport,
    )
    let model = endpoint.compatibleChatModel(
      id: "legacy-vllm",
      support: .openAIChatCompletions,
    ) {
      $0.compatible.usesLegacyMaxTokens = true
      $0.compatible.includesStreamUsage = false
      $0.tokenUsageObserver = { usage in
        observedUsage.withLock { $0.append(usage) }
      }
    }

    let image = try makeTestImage()
    let session = LanguageModelSession(model: model)
    let reply = try await session.respond(
      to: Prompt {
        "Describe this"
        Attachment(image)
      },
      options: GenerationOptions(maximumResponseTokens: 256),
    )
    #expect(reply.content == "Seen image.")

    let reqBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(reqBody["max_tokens"] == .integer(256))
    #expect(reqBody["max_completion_tokens"] == nil)
    #expect(reqBody["stream_options"] == nil)

    let userParts = try #require(reqBody["messages"]?[0]?["content"]?.arrayValue)
    let imageURL = try #require(
      userParts.first(where: { $0["type"] == .string("image_url") })?["image_url"]?["url"]?.stringValue)
    #expect(imageURL.hasPrefix("data:image/"))

    let usages = observedUsage.withLock { $0 }
    #expect(usages.count == 1)
    #expect(usages[0].inputTokens == 20)
    #expect(usages[0].outputTokens == 3)
  }

  @Test("compatibleResponsesModel injects reasoning.encrypted_content into include alongside hosted tool selectors")
  func responsesRequestsEncryptedReasoning() async throws {
    let sse = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_enc","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"OK"}]}],"usage":{"input_tokens":5,"output_tokens":1,"total_tokens":6}}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]),
      .stream(chunks: [Data(sse.utf8)]),
    ])
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: transport,
    )

    let plainModel = endpoint.compatibleResponsesModel(id: "meta-llama-4") {
      $0.compatible.requestsEncryptedReasoning = true
    }
    _ = try await LanguageModelSession(model: plainModel).respond(to: "Hi")

    let plainReq = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(plainReq["include"] == .array([.string("reasoning.encrypted_content")]))

    let hostedModel = endpoint.compatibleResponsesModel(
      id: "meta-llama-4",
      hostedTools: [.webSearch()],
    ) {
      $0.compatible.requestsEncryptedReasoning = true
    }
    _ = try await LanguageModelSession(model: hostedModel).respond(to: "Search")

    let hostedReq = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let includeValues = try #require(hostedReq["include"]?.arrayValue)
    let includeStrings = includeValues.compactMap(\.stringValue)
    #expect(includeStrings.contains("reasoning.encrypted_content"))
    #expect(includeStrings.contains("web_search_call.action.sources"))
    #expect(Set(includeStrings).count == includeStrings.count)
  }

  @Test("HTTP 400 propagates directly without automatic parameter stripping or schema fallback (ADR 0003)")
  func http400PropagatesWithoutFallback() async throws {
    let errorBody =
      #"{"error":{"message":"Unsupported parameter max_completion_tokens","type":"invalid_request_error","code":"unsupported_parameter"}}"#
    let transport = StubHTTPTransport([
      .json(statusCode: 400, body: errorBody)
    ])
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: transport,
    )
    let model = endpoint.compatibleChatModel(id: "strict-gateway") {
      $0.compatible.usesLegacyMaxTokens = false
    }

    do {
      _ = try await LanguageModelSession(model: model).respond(
        to: "Hello",
        options: GenerationOptions(maximumResponseTokens: 64),
      )
      Issue.record("Expected HTTP 400 failure")
    } catch let error as RemoteModelError {
      guard case .httpError(let statusCode, let providerCode, _, _) = error else {
        Issue.record("Expected RemoteModelError.httpError for HTTP 400, got \(error)")
        return
      }
      #expect(statusCode == 400)
      #expect(providerCode == "unsupported_parameter")
    }
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Explicit compatible dialects preserve finite gateway-specific sampling values")
  func gatewaySampling() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#),
      .json(body: #"{"status":"completed","output_text":"ok"}"#),
    ])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    for session in [
      LanguageModelSession(model: endpoint.compatibleChatModel(id: "m")),
      LanguageModelSession(model: endpoint.compatibleResponsesModel(id: "m")),
    ] {
      try await session.respond(to: "Hi", options: .init(temperature: 2.5))
    }
    try #require(transport.recordedRequests.count == 2)
    for request in transport.recordedRequests {
      let body = try TestJSON.parse(try #require(request.body))
      #expect(body["temperature"] == .double(2.5))
    }
  }

  @Test("Per-turn conflicts throw RemoteModelError.invalidRequest before authentication or HTTP dispatch")
  func perTurnConflictsThrowInvalidRequestBeforeAuth() async throws {
    let authCalls = Mutex<Int>(0)
    let transport = StubHTTPTransport([])
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .apiKey {
        authCalls.withLock { $0 += 1 }
        return "sk-should-not-be-called"
      },
      transport: transport,
    )

    let chatModel = endpoint.compatibleChatModel(id: "m")
    do {
      _ = try await LanguageModelSession(model: chatModel).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(top: 10)),
      )
      Issue.record("Expected invalidRequest for top-K on Chat Completions")
    } catch let error as RemoteModelError {
      guard case .invalidRequest = error else {
        Issue.record("Expected invalidRequest, got \(error)")
        return
      }
    }

    let responsesModel = endpoint.compatibleResponsesModel(id: "m")
    do {
      _ = try await LanguageModelSession(model: responsesModel).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(probabilityThreshold: 0.9, seed: 42)),
      )
      Issue.record("Expected invalidRequest for seed on Responses")
    } catch let error as RemoteModelError {
      guard case .invalidRequest = error else {
        Issue.record("Expected invalidRequest, got \(error)")
        return
      }
    }

    #expect(authCalls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test(
    "Incompatible 2xx frames preserve real HTTP status codes and malformed tool JSON notifies usage before ParsingError"
  )
  func incompatibleEndpointStatusCodesAndMalformedToolJSON() async throws {
    let nonJSONBody = "<html>201 Created</html>"
    let corruptedToolSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_bad","type":"function","function":{"name":"lookup_bounded","arguments":12345}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let malformedToolJSONSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_json","type":"function","function":{"name":"lookup_bounded","arguments":"{not-valid-json"}}]},"finish_reason":"tool_calls"}]}

      data: {"choices":[],"usage":{"prompt_tokens":15,"completion_tokens":6,"total_tokens":21}}

      data: [DONE]

      """

    let transport = StubHTTPTransport([
      .json(statusCode: 201, body: nonJSONBody),
      .stream(
        statusCode: 202,
        chunks: [Data(corruptedToolSSE.utf8)],
      ),
      .stream(chunks: [Data(malformedToolJSONSSE.utf8)]),
    ])
    let observedUsage = Mutex<[RemoteTokenUsage]>([])

    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: transport,
    )
    let model = endpoint.compatibleChatModel(id: "quirky-gateway") {
      $0.compatible.extractsTaggedReasoning = true
      $0.tokenUsageObserver = { usage in
        observedUsage.withLock { $0.append(usage) }
      }
    }
    let session = LanguageModelSession(model: model, tools: [BoundedLookupTool()])

    do {
      _ = try await session.respond(to: "HTML 201")
      Issue.record("Expected incompatibleEndpoint(statusCode: 201)")
    } catch let error as RemoteModelError {
      guard case .incompatibleEndpoint(let statusCode, _, _) = error else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
        return
      }
      #expect(statusCode == 201)
    }

    do {
      _ = try await session.respond(to: "Corrupted tool frame 202")
      Issue.record("Expected incompatibleEndpoint(statusCode: 202)")
    } catch let error as RemoteModelError {
      guard case .incompatibleEndpoint(let statusCode, _, _) = error else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
        return
      }
      #expect(statusCode == 202)
    }

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await session.respond(to: "Malformed tool JSON")
    }
    let usages = observedUsage.withLock { $0 }
    #expect(usages.count == 1)
    #expect(usages[0].inputTokens == 15)
    #expect(usages[0].outputTokens == 6)
  }

  @Test(
    "Unsolicited final Chat usage still reports on ParsingError when includesStreamUsage is false",
    arguments: ["null", "{}", #"{"prompt_tokens":15}"#],
  )
  func unsolicitedUsageReportedOnParsingError(_ preliminary: String) async throws {
    let invalidSSE = """
      data: {"choices":[{"delta":{}}],"usage":\(preliminary)}

      data: {"choices":[{"index":0,"delta":{"content":"{\\"score\\":99}"},"finish_reason":"stop"}],"usage":null}

      data: {"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":34,"prompt_tokens_details":{"cached_tokens":40},"completion_tokens_details":{"reasoning_tokens":12}}}

      data: [DONE]

      """
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let transport = StubHTTPTransport([.stream(chunks: [Data(invalidSSE.utf8)])])
    let model = RemoteEndpoint.openAI(authentication: .none, transport: transport).compatibleChatModel(
      id: "legacy-gateway"
    ) {
      $0.compatible.includesStreamUsage = false
      $0.tokenUsageObserver = { usage in
        observedUsage.withLock { $0.append(usage) }
      }
    }
    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await LanguageModelSession(model: model).respond(to: "Rate", generating: GatewayScore.self)
    }
    let reqBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(reqBody["stream_options"] == nil)
    #expect(
      observedUsage.withLock { $0 } == [
        RemoteTokenUsage(inputTokens: 120, outputTokens: 34, cachedInputTokens: 40, reasoningTokens: 12)
      ])
  }

  @Test(
    "Independent output and tool descriptionHints work with non-strict output, jsonObject prompts, and strict envelopes",
    arguments: [true, false],
  )
  func independentSchemaVariationsAcrossNonStrictJSONObjectAndEnvelopes(chat: Bool) async throws {
    let endpointURL = try #require(URL(string: "https://gateway.example.test/v1"))

    // 1. Non-strict output with descriptionHints leaves strict keyword tools untouched and still validates locally.
    let nonStrictReplies = try [#"{"target":"mars"}"#, #"{"target":"mars","retries":99}"#].map { text in
      let content = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
      return StubHTTPResponse.json(
        body: chat
          ? #"{"choices":[{"message":{"content":\#(content)},"finish_reason":"stop"}]}"#
          : #"{"status":"completed","output_text":\#(content)}"#
      )
    }
    let nonStrictTransport = StubHTTPTransport(nonStrictReplies)
    let nonStrictEndpoint = try RemoteEndpoint.openAI(
      baseURL: endpointURL, authentication: .none, transport: nonStrictTransport,
    )
    let nonStrictSchema = OpenAICompatibleSchemaOptions(
      outputConstraintEncoding: .descriptionHints,
      toolConstraintEncoding: .keywords,
    )
    let nonStrictSession =
      chat
      ? LanguageModelSession(
        model: nonStrictEndpoint.compatibleChatModel(id: "gw") {
          $0.structuredOutput = .jsonSchema(.init(strict: false))
          $0.compatible.schema = nonStrictSchema
        },
        tools: [OptionalBoundedTool()],
      )
      : LanguageModelSession(
        model: nonStrictEndpoint.compatibleResponsesModel(id: "gw") {
          $0.structuredOutput = .jsonSchema(.init(strict: false))
          $0.compatible.schema = nonStrictSchema
        },
        tools: [OptionalBoundedTool()],
      )
    let answer = try await nonStrictSession.respond(to: "Ping", generating: OptionalBoundedTool.Arguments.self)
    #expect(answer.content.retries == nil)

    let nonStrictReq = try TestJSON.parse(try #require(nonStrictTransport.recordedRequests[0].body))
    let format = try #require(chat ? nonStrictReq["response_format"]?["json_schema"] : nonStrictReq["text"]?["format"])
    #expect(format["strict"] == .bool(false))
    #expect(format["schema"]?["required"] == .array([.string("target")]))
    let outRetries = try #require(format["schema"]?["properties"]?["retries"])
    #expect(outRetries["minimum"] == nil)
    #expect(outRetries["description"]?.stringValue?.contains("Minimum value: 1.") == true)

    let strictTool = try #require(chat ? nonStrictReq["tools"]?[0]?["function"] : nonStrictReq["tools"]?[0])
    #expect(strictTool["strict"] == .bool(true))
    #expect(strictTool["parameters"]?["required"] == .array([.string("target"), .string("retries")]))
    #expect(strictTool["parameters"]?["properties"]?["retries"]?["minimum"] == .integer(1))

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await nonStrictSession.respond(to: "Again", generating: OptionalBoundedTool.Arguments.self)
    }

    // 2. `.jsonObject` prompt always keeps keyword constraints even when toolConstraintEncoding is `.descriptionHints`.
    let badToolSSE =
      chat
      ? """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_oob","type":"function","function":{"name":"ping_tool","arguments":"{\\"target\\":\\"mars\\",\\"retries\\":99}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
      : """
      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"id":"fc_oob","type":"function_call","call_id":"call_oob","name":"ping_tool","arguments":"{\\"target\\":\\"venus\\",\\"retries\\":99}"}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_oob","status":"completed"}}

      data: [DONE]

      """
    let tool = OptionalBoundedTool()
    let jsonObjTransport = StubHTTPTransport([.stream(chunks: [Data(badToolSSE.utf8)])])
    let jsonObjEndpoint = try RemoteEndpoint.openAI(
      baseURL: endpointURL, authentication: .none, transport: jsonObjTransport,
    )
    let toolHintsSchema = OpenAICompatibleSchemaOptions(toolConstraintEncoding: .descriptionHints)
    let jsonObjSession =
      chat
      ? LanguageModelSession(
        model: jsonObjEndpoint.compatibleChatModel(id: "gw") {
          $0.structuredOutput = .jsonObject
          $0.compatible.schema = toolHintsSchema
        },
        tools: [tool],
      )
      : LanguageModelSession(
        model: jsonObjEndpoint.compatibleResponsesModel(id: "gw") {
          $0.structuredOutput = .jsonObject
          $0.compatible.schema = toolHintsSchema
        },
        tools: [tool],
      )
    do {
      _ = try await jsonObjSession.respond(to: "Ping", generating: GatewayScore.self)
      Issue.record("Expected invalid tool arguments to fail before invocation")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains("99"))
      #expect(error.debugDescription.contains("retries"))
    }
    #expect(tool.callCount.withLock { $0 } == 0)
    let jsonObjReq = try TestJSON.parse(try #require(jsonObjTransport.recordedRequests[0].body))
    let instructions = try #require(
      (chat ? jsonObjReq["messages"]?[0]?["content"] : jsonObjReq["instructions"])?.stringValue)
    #expect(instructions.contains(#""minimum":1"#))
    #expect(!instructions.contains("Minimum value: 1."))
    let hintTool = try #require(chat ? jsonObjReq["tools"]?[0]?["function"] : jsonObjReq["tools"]?[0])
    #expect(hintTool["strict"] == .bool(true))
    #expect(hintTool["parameters"]?["properties"]?["retries"]?["minimum"] == nil)
    #expect(
      hintTool["parameters"]?["properties"]?["retries"]?["description"]?.stringValue?.contains("Minimum value: 1.")
        == true)

    // 3. Strict envelope with outputConstraintEncoding: .descriptionHints validates inner array elements locally.
    let innerArray = #"[{"value":"tea","count":6}]"#
    let wrapped = #"{"value":\#(innerArray)}"#
    let quotedWrapped = String(decoding: try JSONEncoder().encode(wrapped), as: UTF8.self)
    let envTransport = StubHTTPTransport([
      .json(
        body: chat
          ? #"{"choices":[{"message":{"content":\#(quotedWrapped)},"finish_reason":"stop"}]}"#
          : #"{"status":"completed","output_text":\#(quotedWrapped)}"#)
    ])
    let envEndpoint = try RemoteEndpoint.openAI(baseURL: endpointURL, authentication: .none, transport: envTransport)
    let envSession =
      chat
      ? LanguageModelSession(
        model: envEndpoint.compatibleChatModel(id: "gw") {
          $0.compatible.schema.outputConstraintEncoding = .descriptionHints
        })
      : LanguageModelSession(
        model: envEndpoint.compatibleResponsesModel(id: "gw") {
          $0.compatible.schema.outputConstraintEncoding = .descriptionHints
        })
    do {
      _ = try await envSession.respond(to: "Entries", generating: [GatewayEnvelopeEntry].self)
      Issue.record("Expected count outside original guide to fail")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent == innerArray)
      #expect(error.debugDescription.contains("$[0].count"))
    }
  }

  @Test(
    "Tool descriptionHints still rejects lossy large integer IDs before tool invocation",
    arguments: [
      "9007199254740992", "9007199254740993", "9007199254740993.0", "9007199254740993e0",
      "9007199254740993.00000000000000000000000000000000000000001",
    ],
  )
  func toolDescriptionHintsRejectsLossyLargeIntegers(id: String) async throws {
    let badLargeIntSSE = """
      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_big","type":"function","function":{"name":"large_int_tool","arguments":"{\\"id\\":\(id)}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let tool = CompatibleLargeIntTool()
    let transport = StubHTTPTransport([.stream(chunks: [Data(badLargeIntSSE.utf8)])])
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: transport,
    )
    let model = endpoint.compatibleChatModel(id: "compat-chat") {
      $0.compatible.schema.toolConstraintEncoding = .descriptionHints
    }
    do {
      _ = try await LanguageModelSession(model: model, tools: [tool]).respond(to: "Run tool")
      Issue.record("Expected GeneratedContent.ParsingError for \(id)")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains(id))
      #expect(error.debugDescription.contains("id"))
    }
    #expect(tool.receivedIDs.withLock { $0.isEmpty })
  }

  @Test("Responses requestsEncryptedReasoning sends include on every round independently of reasoningScope pruning")
  func responsesEncryptedReasoningMultiRoundAndPruning() async throws {
    let round1SSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"Check"}],"encrypted_content":"enc_meta_1"},{"type":"function_call","id":"fc_1","call_id":"call_1","name":"lookup_bounded","arguments":"{\\"quantity\\":3}"}],"usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16}}}

      """
    let round2SSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_2","status":"completed","output":[{"type":"message","id":"msg_2","role":"assistant","content":[{"type":"output_text","text":"Done"}]}],"usage":{"input_tokens":12,"output_tokens":2,"total_tokens":14}}}

      """
    let turn2SSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_3","status":"completed","output":[{"type":"message","id":"msg_3","role":"assistant","content":[{"type":"output_text","text":"Welcome"}]}],"usage":{"input_tokens":14,"output_tokens":2,"total_tokens":16}}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(round1SSE.utf8)]),
      .stream(chunks: [Data(round2SSE.utf8)]),
      .stream(chunks: [Data(turn2SSE.utf8)]),
    ])
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: transport,
    )
    let model = endpoint.compatibleResponsesModel(id: "meta-llama-4") {
      $0.reasoningScope = .currentTurn
      $0.compatible.requestsEncryptedReasoning = true
    }
    let session = LanguageModelSession(model: model, tools: [BoundedLookupTool()])
    _ = try await session.respond(to: "Check 3")
    _ = try await session.respond(to: "Thanks")

    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 3)
    for body in bodies {
      #expect(body["include"] == .array([.string("reasoning.encrypted_content")]))
      #expect(body["store"] == .bool(false))
    }
    let req2Input = try #require(bodies[1]["input"]?.arrayValue)
    #expect(
      req2Input.contains { $0["type"] == .string("reasoning") && $0["encrypted_content"] == .string("enc_meta_1") })
    let req3Input = try #require(bodies[2]["input"]?.arrayValue)
    #expect(!req3Input.contains { $0["type"] == .string("reasoning") })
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
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1.0)
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    return try #require(context.makeImage())
  }
}
