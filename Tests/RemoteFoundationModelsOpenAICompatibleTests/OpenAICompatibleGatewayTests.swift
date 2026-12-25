import CoreGraphics
import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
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

@Suite("OpenAICompatible generic gateway hooks")
struct OpenAICompatibleGatewayTests {
  @Test("Chat Completions .compatible applies descriptionHints and still enforces local schema validation")
  func chatDescriptionHintsAndLocalValidation() async throws {
    let validBody =
      #"{"choices":[{"message":{"content":"{\"score\":7}"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":4,"total_tokens":14}}"#
    let invalidBody =
      #"{"choices":[{"message":{"content":"{\"score\":99}"},"finish_reason":"stop"}],"usage":{"prompt_tokens":11,"completion_tokens":5,"total_tokens":16}}"#
    let transport = StubHTTPTransport([.json(body: validBody), .json(body: invalidBody)])
    let observedUsage = Mutex<[RemoteTokenUsage]>([])

    let model = OpenAIChatCompletionsModel.compatible(
      id: "local-qwen",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
        authentication: .none,
        transport: transport,
      ),
      options: .init(tools: .init(schema: .init(strict: false))),
      compatible: .init(
        schema: .init(
          outputConstraintEncoding: .descriptionHints,
          toolConstraintEncoding: .descriptionHints,
        )
      ),
      tokenUsageObserver: { usage in
        observedUsage.withLock { $0.append(usage) }
      },
    )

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

  @Test("Chat Completions .compatible supports wrapsNonObjectRoots: false with bare strict scalar/array roots")
  func chatBareNonObjectRoots() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"choices":[{"message":{"content":"[\"alpha\",\"beta\"]"},"finish_reason":"stop"}]}"#)
    ])
    let model = OpenAIChatCompletionsModel.compatible(
      id: "bare-root-gateway",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
        authentication: .none,
        transport: transport,
      ),
      compatible: .init(schema: .init(wrapsNonObjectRoots: false)),
    )

    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "List two tags", generating: [String].self)
    #expect(response.content == ["alpha", "beta"])

    let reqBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let wireSchema = try #require(reqBody["response_format"]?["json_schema"]?["schema"]?.objectValue)
    #expect(wireSchema["type"] == .string("array"))
    #expect(wireSchema["properties"] == nil)
  }

  @Test("Responses .compatible applies descriptionHints and wrapsNonObjectRoots: false while keeping local validation")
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

    let model = OpenAIResponsesModel.compatible(
      id: "meta-llama-4",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
        authentication: .none,
        transport: transport,
      ),
      options: .init(tools: .init(schema: .init(strict: false))),
      compatible: .init(
        schema: .init(
          outputConstraintEncoding: .descriptionHints,
          toolConstraintEncoding: .descriptionHints,
          wrapsNonObjectRoots: false,
        )
      ),
      tokenUsageObserver: { usage in
        observedUsage.withLock { $0.append(usage) }
      },
    )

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

  @Test("Chat Completions .compatible prepares legacy max_tokens, omits stream_options, and preserves attachments")
  func chatPrepareRequestVariationsAndAttachments() async throws {
    let sse = """
      data: {"choices":[{"index":0,"delta":{"content":"Seen image."},"finish_reason":"stop"}],"usage":{"prompt_tokens":20,"completion_tokens":3,"total_tokens":23}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
    let observedUsage = Mutex<[RemoteTokenUsage]>([])

    let model = OpenAIChatCompletionsModel.compatible(
      id: "legacy-vllm",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
        authentication: .none,
        transport: transport,
      ),
      support: .openAIChatCompletions,
      compatible: .init(usesLegacyMaxTokens: true, includesStreamUsage: false),
      tokenUsageObserver: { usage in
        observedUsage.withLock { $0.append(usage) }
      },
    )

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

  @Test("Responses .compatible injects reasoning.encrypted_content into include alongside hosted tool selectors")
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

    let plainModel = OpenAIResponsesModel.compatible(
      id: "meta-llama-4",
      endpoint: endpoint,
      compatible: .init(requestsEncryptedReasoning: true),
    )
    _ = try await LanguageModelSession(model: plainModel).respond(to: "Hi")

    let plainReq = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(plainReq["include"] == .array([.string("reasoning.encrypted_content")]))

    let hostedModel = OpenAIResponsesModel.compatible(
      id: "meta-llama-4",
      endpoint: endpoint,
      hostedTools: [.webSearch()],
      compatible: .init(requestsEncryptedReasoning: true),
    )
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
    let model = OpenAIChatCompletionsModel.compatible(
      id: "strict-gateway",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
        authentication: .none,
        transport: transport,
      ),
      compatible: .init(usesLegacyMaxTokens: false),
    )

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

    let chatModel = OpenAIChatCompletionsModel.compatible(id: "m", endpoint: endpoint)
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

    let responsesModel = OpenAIResponsesModel.compatible(id: "m", endpoint: endpoint)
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

    let model = OpenAIChatCompletionsModel.compatible(
      id: "quirky-gateway",
      endpoint: try .openAI(
        baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
        authentication: .none,
        transport: transport,
      ),
      compatible: .init(extractsTaggedReasoning: true),
      tokenUsageObserver: { usage in
        observedUsage.withLock { $0.append(usage) }
      },
    )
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
