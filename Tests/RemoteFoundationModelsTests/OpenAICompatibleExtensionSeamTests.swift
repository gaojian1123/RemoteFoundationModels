import Foundation
import FoundationModels
import RemoteFoundationModelsCore
import RemoteFoundationModelsOpenAI
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

private struct SeamResponseMetadata: Sendable, Equatable {
  var cost: Double?
  var provider: String?
  var servedModel: String?
}

@Generable
private struct SeamBoundedScore {
  @Guide(description: "Score from 1 to 10", .range(1...10))
  var score: Int
}

private struct SeamEchoTool: Tool {
  let name = "seam_echo"
  let description = "Echo input."

  @Generable
  struct Arguments {
    @Guide(description: "Text")
    var text: String
  }

  func call(arguments: Arguments) async throws -> String {
    "{\"echo\":\"\(arguments.text)\"}"
  }
}

private struct MockAggregatorExtension: OpenAICompatibleExtension {
  var rejectsConfig: Bool = false
  var suppressesReasoning: Bool = false
  var replayScope: ReasoningReplayScope? = .allTurns
  var extraRouteField: String?

  func validateConfiguration(modelID: String) throws {
    if rejectsConfig {
      throw RemoteModelError.invalidConfiguration(message: "Invalid mock aggregator fallback list.")
    }
  }

  func effectiveReasoningScope(base: ReasoningReplayScope?) -> ReasoningReplayScope? {
    suppressesReasoning ? nil : (replayScope ?? base)
  }

  func prepareRequest(_ body: inout JSONObject, context: OpenAIRequestPreparationContext) throws {
    if let extraRouteField {
      body["mock_route"] = .string(extraRouteField)
    }
  }

  func makeStreamExtension(wireProtocol: OpenAIWireProtocol) -> (any OpenAIStreamExtension)? {
    MockAggregatorStreamExtension(wireProtocol: wireProtocol)
  }

  func encodeReplay(_ payload: inout OpenAIReplayPayload, context: OpenAIReplayContext) {
    guard context.wireProtocol == .chatCompletions,
      !suppressesReasoning,
      var msg = payload.chatAssistantMessage
    else {
      return
    }
    let tokens = context.sameOriginReasonings.compactMap { $0.metadata["mock.opaque_sig"] }
    if let first = tokens.first, !first.isEmpty {
      msg["mock_replayed_sig"] = .string(first)
      payload.hasReplayedReasoning = true
      payload.chatAssistantMessage = msg
    }
  }
}

private struct MockAggregatorStreamExtension: OpenAIStreamExtension {
  let wireProtocol: OpenAIWireProtocol
  private var cost: Double?
  private var provider: String?
  private var servedModel: String?
  private var opaqueSig: String?

  init(wireProtocol: OpenAIWireProtocol) {
    self.wireProtocol = wireProtocol
  }

  mutating func ingest(
    payload: JSONObject,
    streaming: Bool,
    toolCalls: [OpenAIStreamToolCallDelta],
  ) -> OpenAIStreamExtensionUpdate {
    let container = payload["response"]?.objectValue ?? payload
    if let model = container["model"]?.stringValue, !model.isEmpty {
      servedModel = model
    }
    if let prov = container["provider"]?.stringValue ?? payload["provider"]?.stringValue, !prov.isEmpty {
      provider = prov
    }
    if let usageCost = container["usage"]?["cost"]?.doubleValue ?? payload["usage"]?["cost"]?.doubleValue {
      cost = usageCost
    }
    if wireProtocol == .chatCompletions {
      let choice = payload["choices"]?.arrayValue?.first?.objectValue
      let message = (streaming ? choice?["delta"]?.objectValue : nil) ?? choice?["message"]?.objectValue
      if let sig = message?["mock_sig"]?.stringValue, !sig.isEmpty {
        opaqueSig = sig
        return OpenAIStreamExtensionUpdate(deltas: [.reasoning("thinking")])
      }
    }
    return OpenAIStreamExtensionUpdate()
  }

  func finalize() -> OpenAIExtensionTurnResult {
    var meta: [String: String] = [:]
    if let opaqueSig {
      meta["mock.opaque_sig"] = opaqueSig
    }
    let responseMeta: (any Sendable)? =
      (cost != nil || provider != nil || servedModel != nil)
      ? SeamResponseMetadata(cost: cost, provider: provider, servedModel: servedModel)
      : nil
    return OpenAIExtensionTurnResult(
      servedModelID: servedModel,
      reasoningReplayMetadata: meta,
      responseMetadata: responseMeta,
    )
  }
}

@Suite("OpenAICompatibleExtension package seam")
struct OpenAICompatibleExtensionSeamTests {
  @Test("validateConfiguration rejects invalid static config before auth or HTTP dispatch")
  func validateConfigurationFailsFastBeforeAuth() async throws {
    let authCalls = Mutex<Int>(0)
    let transport = StubHTTPTransport([])
    let endpoint = RemoteEndpoint.openAI(
      authentication: .apiKey {
        authCalls.withLock { $0 += 1 }
        return "sk-never"
      },
      transport: transport,
    )
    let invalidExt = AnyOpenAICompatibleExtension(MockAggregatorExtension(rejectsConfig: true))
    let chatModel = OpenAIChatCompletionsModel(
      id: "router/auto",
      endpoint: endpoint,
      wireExtension: invalidExt,
    )
    let responsesModel = OpenAIResponsesModel(
      id: "router/auto",
      endpoint: endpoint,
      wireExtension: invalidExt,
    )

    #expect(throws: RemoteModelError.self) {
      _ = try OpenAIChatCompletionsModel.Executor(configuration: chatModel.executorConfiguration)
    }
    #expect(throws: RemoteModelError.self) {
      _ = try OpenAIResponsesModel.Executor(configuration: responsesModel.executorConfiguration)
    }

    do {
      _ = try await LanguageModelSession(model: chatModel).respond(to: "Hi")
      Issue.record("Expected invalidConfiguration")
    } catch let error as RemoteModelError {
      guard case .invalidConfiguration = error else {
        Issue.record("Expected invalidConfiguration, got \(error)")
        return
      }
    }

    #expect(authCalls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test(
    "Chat Completions decodes trailing usage chunk before isTerminal and fires metadata observer before ParsingError")
  func chatTrailingChunkMetadataObserverAndFailureIsolation() async throws {
    let successSSE = """
      data: {"model":"vendor/served-v2","provider":"UpstreamA","choices":[{"index":0,"delta":{"content":"{\\"score\\":8}"},"finish_reason":"stop"}]}

      data: {"model":"vendor/served-v2","provider":"UpstreamA","choices":[],"usage":{"prompt_tokens":10,"completion_tokens":4,"total_tokens":14,"cost":0.0042}}

      data: [DONE]

      """
    let invalidOutputSSE = """
      data: {"model":"vendor/served-v2","provider":"UpstreamB","choices":[{"index":0,"delta":{"content":"{\\"score\\":99}"},"finish_reason":"stop"}]}

      data: {"model":"vendor/served-v2","provider":"UpstreamB","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":5,"total_tokens":17,"cost":0.0055}}

      data: [DONE]

      """
    let invalidToolSSE = """
      data: {"model":"vendor/served-v2","provider":"UpstreamC","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"seam_echo","arguments":"{broken"}}]},"finish_reason":"tool_calls"}]}

      data: {"model":"vendor/served-v2","provider":"UpstreamC","choices":[],"usage":{"prompt_tokens":13,"completion_tokens":6,"total_tokens":19,"cost":0.0061}}

      data: [DONE]

      """
    let embeddedErrorSSE = """
      data: {"error":{"message":"Upstream failure","code":"server_error"}}

      """

    let transport = StubHTTPTransport([
      .stream(chunks: [Data(successSSE.utf8)]),
      .stream(chunks: [Data(invalidOutputSSE.utf8)]),
      .stream(chunks: [Data(invalidToolSSE.utf8)]),
      .stream(chunks: [Data(embeddedErrorSSE.utf8)]),
      .stream(chunks: [Data("data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n".utf8)]),
    ])
    let observed = Mutex<[SeamResponseMetadata]>([])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let ext = AnyOpenAICompatibleExtension(MockAggregatorExtension(extraRouteField: "fast"))

    let modelWithObserver = OpenAIChatCompletionsModel(
      id: "router/auto",
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
      wireExtension: ext,
      responseMetadataObserver: { raw in
        if let meta = raw as? SeamResponseMetadata {
          observed.withLock { $0.append(meta) }
        }
      },
    )
    let modelWithoutObserver = OpenAIChatCompletionsModel(
      id: "router/auto",
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
      wireExtension: ext,
    )
    #expect(modelWithObserver.executorConfiguration == modelWithoutObserver.executorConfiguration)

    let session = LanguageModelSession(model: modelWithObserver, tools: [SeamEchoTool()])
    let ok = try await session.respond(to: "Rate", generating: SeamBoundedScore.self)
    #expect(ok.content.score == 8)

    let req0 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(req0["mock_route"] == .string("fast"))

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await session.respond(to: "Bad score", generating: SeamBoundedScore.self)
    }
    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await session.respond(to: "Bad tool json")
    }
    await #expect(throws: (any Error).self) {
      _ = try await session.respond(to: "Embedded error")
    }
    await #expect(throws: RemoteModelError.self) {
      _ = try await session.respond(to: "Premature EOF")
    }

    let recorded = observed.withLock { $0 }
    #expect(
      recorded == [
        SeamResponseMetadata(cost: 0.0042, provider: "UpstreamA", servedModel: "vendor/served-v2"),
        SeamResponseMetadata(cost: 0.0055, provider: "UpstreamB", servedModel: "vendor/served-v2"),
        SeamResponseMetadata(cost: 0.0061, provider: "UpstreamC", servedModel: "vendor/served-v2"),
      ])
  }

  @Test("Responses decodes terminal response.completed before isTerminal and fires observer before ParsingError")
  func responsesTerminalChunkMetadataObserverAndFailureIsolation() async throws {
    let validSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"r1","model":"vendor/resp-v2","provider":"RespHostA","status":"completed","output":[{"type":"message","id":"m1","role":"assistant","content":[{"type":"output_text","text":"{\\"score\\":6}"}]}],"usage":{"input_tokens":8,"output_tokens":3,"total_tokens":11,"cost":0.0031}}}

      """
    let invalidSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"r2","model":"vendor/resp-v2","provider":"RespHostB","status":"completed","output":[{"type":"message","id":"m2","role":"assistant","content":[{"type":"output_text","text":"{\\"score\\":99}"}]}],"usage":{"input_tokens":9,"output_tokens":4,"total_tokens":13,"cost":0.0039}}}

      """
    let failedSSE = """
      event: response.failed
      data: {"type":"response.failed","response":{"id":"r3","model":"vendor/resp-v2","status":"failed","error":{"message":"boom"}}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(validSSE.utf8)]),
      .stream(chunks: [Data(invalidSSE.utf8)]),
      .stream(chunks: [Data(failedSSE.utf8)]),
    ])
    let observed = Mutex<[SeamResponseMetadata]>([])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let ext = AnyOpenAICompatibleExtension(MockAggregatorExtension())

    let modelWithObserver = OpenAIResponsesModel(
      id: "router/auto",
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
      wireExtension: ext,
      responseMetadataObserver: { raw in
        if let meta = raw as? SeamResponseMetadata {
          observed.withLock { $0.append(meta) }
        }
      },
    )
    let modelWithoutObserver = OpenAIResponsesModel(
      id: "router/auto",
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
      wireExtension: ext,
    )
    #expect(modelWithObserver.executorConfiguration == modelWithoutObserver.executorConfiguration)

    let session = LanguageModelSession(model: modelWithObserver)
    let ok = try await session.respond(to: "Rate", generating: SeamBoundedScore.self)
    #expect(ok.content.score == 6)

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await session.respond(to: "Invalid", generating: SeamBoundedScore.self)
    }
    await #expect(throws: (any Error).self) {
      _ = try await session.respond(to: "Failed")
    }

    let recorded = observed.withLock { $0 }
    #expect(
      recorded == [
        SeamResponseMetadata(cost: 0.0031, provider: "RespHostA", servedModel: "vendor/resp-v2"),
        SeamResponseMetadata(cost: 0.0039, provider: "RespHostB", servedModel: "vendor/resp-v2"),
      ])
  }

  @Test("servedModelID stamps CanonicalOrigin on Chat and Responses so signatures never cross upstream models")
  func servedModelCanonicalOriginIsolation() async throws {
    // Chat Completions: requested "router/auto", served "vendor/model-a"
    let chatFirst = """
      data: {"model":"vendor/model-a","choices":[{"index":0,"delta":{"mock_sig":"opaque-a","content":"Answer A"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let chatNext = """
      data: {"model":"vendor/model-a","choices":[{"index":0,"delta":{"content":"Follow-up"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let chatTransport = StubHTTPTransport([
      .stream(chunks: [Data(chatFirst.utf8)]),
      .stream(chunks: [Data(chatNext.utf8)]),
      .stream(chunks: [Data(chatNext.utf8)]),
    ])
    let chatEndpoint = RemoteEndpoint.openAI(authentication: .none, transport: chatTransport)
    let chatExt = AnyOpenAICompatibleExtension(MockAggregatorExtension())

    let chatRouterModel = OpenAIChatCompletionsModel(
      id: "router/auto",
      endpoint: chatEndpoint,
      wireExtension: chatExt,
    )
    let chatSession = LanguageModelSession(model: chatRouterModel)
    _ = try await chatSession.respond(to: "First")

    // Turn 2 on "router/auto" has requested origin != served origin ("vendor/model-a"), so signature is NOT replayed.
    _ = try await chatSession.respond(to: "Second via router")
    let routerReq = try TestJSON.parse(try #require(chatTransport.recordedRequests[1].body))
    let routerAssistant = try #require(routerReq["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(routerAssistant["mock_replayed_sig"] == nil)

    // Turn 2 pinned directly to "vendor/model-a" matches stamped CanonicalOrigin and replays the signature!
    let chatPinnedModel = OpenAIChatCompletionsModel(
      id: "vendor/model-a",
      endpoint: chatEndpoint,
      wireExtension: chatExt,
    )
    let pinnedSession = LanguageModelSession(model: chatPinnedModel, transcript: chatSession.transcript)
    _ = try await pinnedSession.respond(to: "Second pinned")
    let pinnedReq = try TestJSON.parse(try #require(chatTransport.recordedRequests[2].body))
    let pinnedAssistant = try #require(pinnedReq["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(pinnedAssistant["mock_replayed_sig"] == .string("opaque-a"))

    // Responses: requested "router/auto", served "vendor/resp-a" with encrypted_content
    let respFirst = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"r1","model":"vendor/resp-a","status":"completed","output":[{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"step"}],"encrypted_content":"enc-sig-a"},{"type":"message","id":"m1","role":"assistant","content":[{"type":"output_text","text":"Done A"}]}]}}

      """
    let respNext = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"r2","model":"vendor/resp-a","status":"completed","output":[{"type":"message","id":"m2","role":"assistant","content":[{"type":"output_text","text":"Next"}]}]}}

      """
    let respTransport = StubHTTPTransport([
      .stream(chunks: [Data(respFirst.utf8)]),
      .stream(chunks: [Data(respNext.utf8)]),
      .stream(chunks: [Data(respNext.utf8)]),
      .stream(chunks: [Data(respNext.utf8)]),
    ])
    let respEndpoint = RemoteEndpoint.openAI(authentication: .none, transport: respTransport)

    let respRouterModel = OpenAIResponsesModel(
      id: "router/auto",
      endpoint: respEndpoint,
      options: .init(reasoningScope: .allTurns),
      wireExtension: AnyOpenAICompatibleExtension(MockAggregatorExtension(replayScope: .allTurns)),
    )
    let respSession = LanguageModelSession(model: respRouterModel)
    _ = try await respSession.respond(to: "First")

    // Re-calling "router/auto" must NOT replay "enc-sig-a" because stamped origin is "vendor/resp-a".
    _ = try await respSession.respond(to: "Second via router")
    let respRouterReq = try TestJSON.parse(try #require(respTransport.recordedRequests[1].body))
    let respRouterInputs = try #require(respRouterReq["input"]?.arrayValue)
    #expect(!respRouterInputs.contains { $0["type"] == .string("reasoning") })

    // Re-calling pinned "vendor/resp-a" DOES replay "enc-sig-a".
    let respPinnedModel = OpenAIResponsesModel(
      id: "vendor/resp-a",
      endpoint: respEndpoint,
      options: .init(reasoningScope: .allTurns),
      wireExtension: AnyOpenAICompatibleExtension(MockAggregatorExtension(replayScope: .allTurns)),
    )
    _ = try await LanguageModelSession(model: respPinnedModel, transcript: respSession.transcript).respond(to: "Pinned")
    let respPinnedReq = try TestJSON.parse(try #require(respTransport.recordedRequests[2].body))
    let respPinnedInputs = try #require(respPinnedReq["input"]?.arrayValue)
    #expect(respPinnedInputs.contains { $0["encrypted_content"] == .string("enc-sig-a") })

    // Re-calling pinned "vendor/resp-a" with suppressesReasoning == true drops encrypted reasoning while preserving text.
    let respSuppressedModel = OpenAIResponsesModel(
      id: "vendor/resp-a",
      endpoint: respEndpoint,
      options: .init(reasoningScope: .allTurns),
      wireExtension: AnyOpenAICompatibleExtension(MockAggregatorExtension(suppressesReasoning: true)),
    )
    _ = try await LanguageModelSession(model: respSuppressedModel, transcript: respSession.transcript).respond(
      to: "Suppressed"
    )
    let respSuppressedReq = try TestJSON.parse(try #require(respTransport.recordedRequests[3].body))
    let respSuppressedInputs = try #require(respSuppressedReq["input"]?.arrayValue)
    #expect(!respSuppressedInputs.contains { $0["type"] == .string("reasoning") })
    #expect(
      respSuppressedInputs.contains {
        $0["role"] == .string("assistant") && $0["content"]?[0]?["text"] == .string("Done A")
      })
  }
}
