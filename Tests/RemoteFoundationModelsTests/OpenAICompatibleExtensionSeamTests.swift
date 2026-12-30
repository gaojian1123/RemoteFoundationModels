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

  func prepareRequest(_ body: inout JSONObject) throws {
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

  @Test(
    "Responses Hook 3 integrates extension text deltas for schema validation, honors handledMessageContent, forwards tool-call deltas, and persists replay metadata"
  )
  func responsesHook3FullSymmetry() async throws {
    struct Hook3ResponsesExtension: OpenAICompatibleExtension {
      func effectiveReasoningScope(base: ReasoningReplayScope?) -> ReasoningReplayScope? {
        .allTurns
      }

      func makeStreamExtension(wireProtocol: OpenAIWireProtocol) -> (any OpenAIStreamExtension)? {
        guard wireProtocol == .responses else { return nil }
        return Hook3ResponsesStreamExtension()
      }

      func encodeReplay(_ payload: inout OpenAIReplayPayload, context: OpenAIReplayContext) {
        guard context.wireProtocol == .responses else { return }
        // Stamp extension-persisted tool call replay metadata onto the corresponding function_call record.
        for call in context.toolCalls where call.isSameOrigin {
          if let sig = call.metadata["mock.tc_sig"],
            let idx = payload.responsesItems.firstIndex(where: {
              $0.item["type"] == .string("function_call") && $0.item["call_id"] == .string(call.callID)
            })
          {
            payload.responsesItems[idx].item["replayed_tc_sig"] = .string(sig)
          }
        }
        // Stamp extension-persisted reasoning metadata onto the corresponding reasoning record.
        for entry in context.sameOriginReasonings {
          if let rsMeta = entry.metadata["mock.rs_meta"],
            let idx = payload.responsesItems.firstIndex(where: { $0.item["type"] == .string("reasoning") })
          {
            payload.responsesItems[idx].item["replayed_rs_meta"] = .string(rsMeta)
          }
        }
      }
    }

    struct Hook3ResponsesStreamExtension: OpenAIStreamExtension {
      private var tcSigs: [OpenAIToolCallSlot: String] = [:]
      private var reasoningSig: String?
      private var reasoningMeta: String?
      private var observedUnaryToolCall = false
      private var pendingTail = ""

      mutating func ingest(
        payload: JSONObject,
        streaming: Bool,
        toolCalls: [OpenAIStreamToolCallDelta],
      ) -> OpenAIStreamExtensionUpdate {
        for tc in toolCalls {
          if !streaming { observedUnaryToolCall = true }
          if let sig = tc.rawObject["vendor_tc_sig"]?.stringValue, !sig.isEmpty {
            tcSigs[tc.slot] = sig
          }
        }
        let container = payload["response"]?.objectValue ?? payload
        if let sig = container["vendor_rs_sig"]?.stringValue, !sig.isEmpty {
          reasoningSig = sig
        }
        if let meta = container["vendor_rs_meta"]?.stringValue, !meta.isEmpty {
          reasoningMeta = meta
        }

        // Case A: handledMessageContent == true strips "RAW_PREFIX" / "SILENT_PREFIX" or buffers "BUFFER_TAIL:".
        if payload["type"] == .string("response.output_text.delta"),
          let delta = payload["delta"]?.stringValue
        {
          if delta.hasPrefix("RAW_PREFIX") {
            let cleaned = String(delta.dropFirst("RAW_PREFIX".count))
            return OpenAIStreamExtensionUpdate(
              deltas: [.reasoning("stripped"), .text(cleaned)],
              handledMessageContent: true,
            )
          }
          if delta.hasPrefix("SILENT_PREFIX") {
            let cleaned = String(delta.dropFirst("SILENT_PREFIX".count))
            return OpenAIStreamExtensionUpdate(
              deltas: [.text(cleaned)],
              handledMessageContent: true,
            )
          }
          if delta.hasPrefix("BUFFER_TAIL:") {
            pendingTail += String(delta.dropFirst("BUFFER_TAIL:".count))
            return OpenAIStreamExtensionUpdate(deltas: [], handledMessageContent: true)
          }
        }

        // Case B: streaming snapshot rewrite on response.completed with handledMessageContent: true.
        if let snapshotOverride = container["vendor_snapshot_override"]?.stringValue, !snapshotOverride.isEmpty {
          return OpenAIStreamExtensionUpdate(
            deltas: [.text(snapshotOverride)],
            handledMessageContent: true,
          )
        }
        // Empty-delta handledMessageContent: true on response.completed must keep prior delta-rewritten slot text.
        if container["vendor_ack_handled"]?.boolValue == true {
          return OpenAIStreamExtensionUpdate(deltas: [], handledMessageContent: true)
        }

        // Case C: handledMessageContent == false emits text from custom vendor_text field.
        if let vendorText = container["vendor_text"]?.stringValue, !vendorText.isEmpty {
          return OpenAIStreamExtensionUpdate(
            deltas: [.text(vendorText)],
            handledMessageContent: false,
          )
        }

        return OpenAIStreamExtensionUpdate()
      }

      mutating func finish() -> [OpenAIExtensionStreamDelta] {
        guard !pendingTail.isEmpty else { return [] }
        let tail = pendingTail
        pendingTail = ""
        return [.text(tail)]
      }

      func finalize() -> OpenAIExtensionTurnResult {
        var tcMeta: [OpenAIToolCallSlot: [String: String]] = [:]
        for (slot, sig) in tcSigs {
          tcMeta[slot] = [
            "mock.tc_sig": sig,
            "mock.unary": observedUnaryToolCall ? "true" : "false",
          ]
        }
        var rsMeta: [String: String] = [:]
        if let reasoningMeta { rsMeta["mock.rs_meta"] = reasoningMeta }
        return OpenAIExtensionTurnResult(
          reasoningSignature: reasoningSig.map { Data($0.utf8) },
          reasoningReplayMetadata: rsMeta,
          toolCallReplayMetadata: tcMeta,
        )
      }
    }

    // 1. Valid extension-rewritten text split across partial-rewrite frames passes schema validation.
    let rewrittenValidSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m1","delta":"RAW_PREFIX{\\"score\\":"}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m1","delta":"7}"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_ok","status":"completed","vendor_ack_handled":true,"output":[{"type":"message","id":"m1","role":"assistant","content":[{"type":"output_text","text":"RAW_PREFIX{\\"score\\":7}"}]}],"usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}}

      """
    // 1a. Unphased structured output with untouched prefix chunk 1 + rewritten chunk 2 keeps full JSON
    //     and holds behind the Committed Output Barrier so a pre-commit stream failure can retry cleanly.
    let unphasedRetryFailSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_u0","delta":"{\\"score\\":"}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_u0","delta":"SILENT_PREFIX6}"}

      """
    let unphasedPrefixThenRewriteSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_u1","delta":"{\\"score\\":"}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_u1","delta":"SILENT_PREFIX6}"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_u1","status":"completed","output":[{"type":"message","id":"m_u1","role":"assistant","content":[{"type":"output_text","text":"{\\"score\\":SILENT_PREFIX6}"}]}],"usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}}

      """
    // 1b. Structured output with suppressed `commentary` phase + rewritten `final_answer` phase never leaks commentary.
    let commentaryAndRewrittenFinalSSE = """
      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"m_c","role":"assistant","phase":"commentary","content":[]}}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_c","delta":"Thinking privately..."}

      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":1,"item":{"type":"message","id":"m_f","role":"assistant","phase":"final_answer","content":[]}}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":1,"item_id":"m_f","delta":"RAW_PREFIX{\\"score\\":8}"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_cf","status":"completed","output":[{"type":"message","id":"m_c","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"Thinking privately..."}]},{"type":"message","id":"m_f","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"RAW_PREFIX{\\"score\\":8}"}]}],"usage":{"input_tokens":7,"output_tokens":4,"total_tokens":11}}}

      """
    // 1c. Free-text partial rewrite across untouched + rewritten + SSE-header-only untouched chunk preserves
    //     all chunks and keeps citation URLs/titles while omitting invalid character offsets.
    let partialFreeTextSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_ft","delta":"Hello "}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_ft","delta":"RAW_PREFIXworld"}

      event: response.output_text.delta
      data: {"output_index":0,"item_id":"m_ft","delta":"!"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_ft","status":"completed","vendor_rs_sig":"ext-text-sig","vendor_rs_meta":"ext-text-meta","output":[{"type":"message","id":"m_ft","role":"assistant","content":[{"type":"output_text","text":"Hello RAW_PREFIXworld!","annotations":[{"type":"url_citation","url":"https://example.test","title":"Example","start_index":0,"end_index":22}]}]}],"usage":{"input_tokens":6,"output_tokens":4,"total_tokens":10}}}

      """
    // 1d. Rewriting chunk 1 of free text + leaving chunk 2 untouched keeps ONE single transcript response entry.
    let firstChunkRewrittenFreeTextSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_first","delta":"RAW_PREFIXHello "}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_first","delta":"world!"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_first","status":"completed","output":[{"type":"message","id":"m_first","role":"assistant","content":[{"type":"output_text","text":"RAW_PREFIXHello world!"}]}],"usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}}

      """
    // 1e. Late phase on output_item.done: unphased item 0 becomes final_answer (no double-counting) and
    //     unphased item 0 becomes commentary (never leaks into item 1's rewritten structured answer).
    let lateFinalAnswerPhaseSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_lf0","delta":"{\\"score\\":"}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"m_lf0","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"{\\"score\\":"}]}}

      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":1,"item":{"type":"message","id":"m_lf1","role":"assistant","phase":"final_answer","content":[]}}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":1,"item_id":"m_lf1","delta":"RAW_PREFIX9}"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_lf","status":"completed","output":[{"type":"message","id":"m_lf0","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"{\\"score\\":"}]},{"type":"message","id":"m_lf1","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"RAW_PREFIX9}"}]}],"usage":{"input_tokens":6,"output_tokens":4,"total_tokens":10}}}

      """
    let lateCommentaryPhaseSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_lc0","delta":"Thinking..."}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"m_lc0","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"Thinking..."}]}}

      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":1,"item":{"type":"message","id":"m_lc1","role":"assistant","phase":"final_answer","content":[]}}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":1,"item_id":"m_lc1","delta":"RAW_PREFIX{\\"score\\":4}"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_lc","status":"completed","output":[{"type":"message","id":"m_lc0","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"Thinking..."}]},{"type":"message","id":"m_lc1","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"RAW_PREFIX{\\"score\\":4}"}]}],"usage":{"input_tokens":6,"output_tokens":4,"total_tokens":10}}}

      """
    // 1f. finish() flushing buffered tail text appends to the SAME ItemSlot (single transcript entry, no newline split),
    //     and streaming response.completed handledMessageContent: true replaces raw snapshot text without duplication.
    let bufferedTailSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_tail","delta":"SILENT_PREFIXHello"}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_tail","delta":"BUFFER_TAIL: world!"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_tail","status":"completed","output":[{"type":"message","id":"m_tail","role":"assistant","content":[{"type":"output_text","text":"SILENT_PREFIXHelloBUFFER_TAIL: world!"}]}],"usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}}

      """
    let streamingSnapshotRewriteSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_snap","status":"completed","vendor_snapshot_override":"{\\"score\\":3}","output":[{"type":"message","id":"m_snap","role":"assistant","content":[{"type":"output_text","text":"RAW_UNPARSABLE"}]}],"usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}}

      """
    let partialFreeTextTurn2 =
      #"{"id":"r_ft2","status":"completed","output":[{"type":"message","id":"m_ft2","role":"assistant","content":[{"type":"output_text","text":"Continued"}]}],"usage":{"input_tokens":9,"output_tokens":2,"total_tokens":11}}"#
    // 2. Out-of-range extension-rewritten text MUST fail GenerationSchema validation (not be dropped!).
    let rewrittenInvalidSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m2","delta":"RAW_PREFIX{\\"score\\":99}"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_bad","status":"completed","output":[{"type":"message","id":"m2","role":"assistant","content":[{"type":"output_text","text":"RAW_PREFIX{\\"score\\":99}"}]}],"usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}}

      """
    // 3. Extension-emitted text from a custom vendor field (no core output_text) is validated by schema.
    let vendorTextUnary =
      #"{"id":"r_v","status":"completed","vendor_text":"{\"score\":5}","output":[],"usage":{"input_tokens":4,"output_tokens":2,"total_tokens":6}}"#
    let vendorTextInvalidUnary =
      #"{"id":"r_vbad","status":"completed","vendor_text":"{\"score\":42}","output":[],"usage":{"input_tokens":4,"output_tokens":2,"total_tokens":6}}"#

    // 4. Streaming tool-call delta observation + reasoningSignature/reasoningReplayMetadata + toolCallReplayMetadata persistence.
    let toolStreamRound1 = """
      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_h3_1","name":"seam_echo","arguments":"","vendor_tc_sig":"tc-sig-stream"}}

      event: response.function_call_arguments.delta
      data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc_1","delta":"{\\"text\\":\\"hi\\"}"}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_h3_1","name":"seam_echo","arguments":"{\\"text\\":\\"hi\\"}"}}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_tc1","status":"completed","vendor_rs_sig":"ext-rsig-1","vendor_rs_meta":"rs-val-1","output":[{"type":"function_call","id":"fc_1","call_id":"call_h3_1","name":"seam_echo","arguments":"{\\"text\\":\\"hi\\"}"}],"usage":{"input_tokens":10,"output_tokens":5,"total_tokens":15}}}

      """
    let toolUnaryRound2 =
      #"{"id":"r_tc2","status":"completed","output":[{"type":"function_call","id":"fc_2","call_id":"call_h3_2","name":"seam_echo","arguments":"{\"text\":\"two\"}","vendor_tc_sig":"tc-sig-unary"}],"usage":{"input_tokens":11,"output_tokens":5,"total_tokens":16}}"#
    let toolFinalRound3 =
      #"{"id":"r_tc3","status":"completed","output":[{"type":"message","id":"m_fin","role":"assistant","content":[{"type":"output_text","text":"All done"}]}],"usage":{"input_tokens":12,"output_tokens":3,"total_tokens":15}}"#

    let transport = StubHTTPTransport([
      .stream(chunks: [Data(rewrittenValidSSE.utf8)]),
      .stream(chunks: [Data(unphasedRetryFailSSE.utf8)], trailingError: URLError(.networkConnectionLost)),
      .stream(chunks: [Data(unphasedPrefixThenRewriteSSE.utf8)]),
      .stream(chunks: [Data(commentaryAndRewrittenFinalSSE.utf8)]),
      .stream(chunks: [Data(firstChunkRewrittenFreeTextSSE.utf8)]),
      .stream(chunks: [Data(lateFinalAnswerPhaseSSE.utf8)]),
      .stream(chunks: [Data(lateCommentaryPhaseSSE.utf8)]),
      .stream(chunks: [Data(bufferedTailSSE.utf8)]),
      .stream(chunks: [Data(streamingSnapshotRewriteSSE.utf8)]),
      .stream(chunks: [Data(partialFreeTextSSE.utf8)]),
      .json(body: partialFreeTextTurn2),
      .stream(chunks: [Data(rewrittenInvalidSSE.utf8)]),
      .json(body: vendorTextUnary),
      .json(body: vendorTextInvalidUnary),
      .stream(chunks: [Data(toolStreamRound1.utf8)]),
      .json(body: toolUnaryRound2),
      .json(body: toolFinalRound3),
    ])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled), reasoningScope: .allTurns),
      wireExtension: AnyOpenAICompatibleExtension(Hook3ResponsesExtension()),
    )
    let retryingModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: endpoint,
      options: .init(
        execution: .init(retryPolicy: RetryPolicy(maxRetries: 1)),
        reasoningScope: .allTurns,
      ),
      wireExtension: AnyOpenAICompatibleExtension(Hook3ResponsesExtension()),
    )

    let schemaSession = LanguageModelSession(model: model)
    let ok = try await schemaSession.respond(to: "Rate", generating: SeamBoundedScore.self)
    #expect(ok.content.score == 7)

    // Unphased structured output with untouched prefix + rewritten chunk 2 stays behind Committed Output Barrier
    // (retryable on premature EOF) and validates complete JSON on retry.
    let unphasedOk = try await LanguageModelSession(model: retryingModel).respond(
      to: "Unphased", generating: SeamBoundedScore.self,
    )
    #expect(unphasedOk.content.score == 6)

    // Suppressed commentary phase never leaks into combinedMessageText when final_answer is rewritten.
    let commentaryOk = try await LanguageModelSession(model: model).respond(
      to: "Commentary", generating: SeamBoundedScore.self,
    )
    #expect(commentaryOk.content.score == 8)

    // Rewriting chunk 1 of free text keeps chunk 1 + untouched chunk 2 in ONE transcript response entry.
    let singleEntrySession = LanguageModelSession(model: model)
    let singleEntryReply = try await singleEntrySession.respond(to: "First chunk rewrite")
    #expect(singleEntryReply.content == "Hello world!")
    let singleResponseEntries = singleEntrySession.transcript.filter {
      if case .response = $0 { return true }
      return false
    }
    #expect(singleResponseEntries.count == 1)

    // Late phase on output_item.done: final_answer never double-counts, commentary never leaks.
    let lateFinalOk = try await LanguageModelSession(model: model).respond(
      to: "Late final", generating: SeamBoundedScore.self,
    )
    #expect(lateFinalOk.content.score == 9)
    let lateCommentaryOk = try await LanguageModelSession(model: model).respond(
      to: "Late commentary", generating: SeamBoundedScore.self,
    )
    #expect(lateCommentaryOk.content.score == 4)

    // finish() tail flush merges into the existing ItemSlot (1 response entry, no extra newline).
    let tailSession = LanguageModelSession(model: model)
    let tailReply = try await tailSession.respond(to: "Tail flush")
    #expect(tailReply.content == "Hello world!")
    #expect(
      tailSession.transcript.filter {
        if case .response = $0 { return true }
        return false
      }.count == 1
    )

    // Streaming snapshot handledMessageContent: true replaces raw text instead of duplicating it.
    let snapOk = try await LanguageModelSession(model: model).respond(
      to: "Snapshot rewrite", generating: SeamBoundedScore.self,
    )
    #expect(snapOk.content.score == 3)

    // Partial free-text rewrite keeps earlier + SSE-header-only later untouched chunks, omits stale citation offsets
    // while keeping the cited URL, and replays extension reasoning BEFORE the streamed text message.
    let freeTextSession = LanguageModelSession(model: model)
    let ft1 = try await freeTextSession.respond(to: "Greet")
    #expect(ft1.content == "Hello world!")
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        let citations = try freeTextSession.transcript.compactMap { entry -> ResponseCitations? in
          guard case .data(let dataEntry) = entry, dataEntry.contentType == ResponseCitations.contentType else {
            return nil
          }
          return try ResponseCitations(dataEntry)
        }
        try #require(citations.count == 1)
        try #require(citations[0].citations.count == 1)
        #expect(citations[0].citations[0].kind == .url(url: "https://example.test", title: "Example"))
        #expect(citations[0].citations[0].utf8StartIndex == nil)
        #expect(citations[0].citations[0].utf8EndIndex == nil)
      }
    #endif
    let ft2 = try await freeTextSession.respond(to: "Follow up")
    #expect(ft2.content == "Continued")
    let ftTurn2Body = try TestJSON.parse(try #require(transport.recordedRequests[10].body))
    let ftTurn2Input = try #require(ftTurn2Body["input"]?.arrayValue)
    let ftReasoningIndex = try #require(ftTurn2Input.firstIndex { $0["type"] == .string("reasoning") })
    let ftMessageIndex = try #require(
      ftTurn2Input.firstIndex { $0["type"] == .string("message") && $0["role"] == .string("assistant") }
    )
    #expect(ftReasoningIndex < ftMessageIndex)
    #expect(ftTurn2Input[ftReasoningIndex]["encrypted_content"] == .string("ext-text-sig"))
    #expect(ftTurn2Input[ftReasoningIndex]["replayed_rs_meta"] == .string("ext-text-meta"))

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await LanguageModelSession(model: model).respond(to: "Bad", generating: SeamBoundedScore.self)
    }

    let vendorSession = LanguageModelSession(model: model)
    let vendorOk = try await vendorSession.respond(to: "Vendor", generating: SeamBoundedScore.self)
    #expect(vendorOk.content.score == 5)

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await LanguageModelSession(model: model).respond(to: "Vendor bad", generating: SeamBoundedScore.self)
    }

    let toolSession = LanguageModelSession(model: model, tools: [SeamEchoTool()])
    let finalReply = try await toolSession.respond(to: "Echo twice")
    #expect(finalReply.content == "All done")

    // Verify Round 2 request replayed streamed toolCallReplayMetadata AND reasoningSignature/reasoningReplayMetadata.
    let round2Body = try TestJSON.parse(try #require(transport.recordedRequests[15].body))
    let round2Input = try #require(round2Body["input"]?.arrayValue)
    let replayedReasoning = try #require(round2Input.first { $0["type"] == .string("reasoning") })
    #expect(replayedReasoning["encrypted_content"] == .string("ext-rsig-1"))
    #expect(replayedReasoning["replayed_rs_meta"] == .string("rs-val-1"))
    let replayedCall1 = try #require(
      round2Input.first { $0["type"] == .string("function_call") && $0["call_id"] == .string("call_h3_1") }
    )
    #expect(replayedCall1["replayed_tc_sig"] == .string("tc-sig-stream"))

    // Verify Round 3 request also replayed unary toolCallReplayMetadata.
    let round3Body = try TestJSON.parse(try #require(transport.recordedRequests[16].body))
    let round3Input = try #require(round3Body["input"]?.arrayValue)
    let replayedCall2 = try #require(
      round3Input.first { $0["type"] == .string("function_call") && $0["call_id"] == .string("call_h3_2") }
    )
    #expect(replayedCall2["replayed_tc_sig"] == .string("tc-sig-unary"))
  }

  @Test(
    "Responses terminal flush policy and snapshot/delta stripping never resurrect raw output_text or leak cut-off output"
  )
  func responsesTerminalFlushAndStrippedOutputSafety() async throws {
    struct FlushAndStripExtension: OpenAICompatibleExtension {
      func makeStreamExtension(wireProtocol: OpenAIWireProtocol) -> (any OpenAIStreamExtension)? {
        guard wireProtocol == .responses else { return nil }
        return FlushAndStripStreamExtension()
      }
    }

    struct FlushAndStripStreamExtension: OpenAIStreamExtension {
      private var buffered = ""
      mutating func ingest(
        payload: JSONObject, streaming: Bool, toolCalls: [OpenAIStreamToolCallDelta],
      ) -> OpenAIStreamExtensionUpdate {
        if payload["type"] == .string("response.output_text.delta"),
          let delta = payload["delta"]?.stringValue
        {
          if delta.hasPrefix("BUF:") {
            buffered += String(delta.dropFirst(4))
            return OpenAIStreamExtensionUpdate(deltas: [], handledMessageContent: true)
          }
          if delta == "THOUGHT_ONLY" {
            return OpenAIStreamExtensionUpdate(deltas: [.reasoning("private")], handledMessageContent: true)
          }
        }
        let container = payload["response"]?.objectValue ?? payload
        if container["strip_snapshot_to_reasoning"]?.boolValue == true {
          return OpenAIStreamExtensionUpdate(deltas: [.reasoning("snap-thought")], handledMessageContent: true)
        }
        return OpenAIStreamExtensionUpdate()
      }

      mutating func finish() -> [OpenAIExtensionStreamDelta] {
        guard !buffered.isEmpty else { return [] }
        let out = buffered
        buffered = ""
        return [.text(out)]
      }
    }

    let prematureEOFSSE =
      "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"item_id\":\"m0\",\"delta\":\"BUF:held\"}\n\n"
    let contentFilterSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m1","delta":"BUF:blocked"}

      event: response.incomplete
      data: {"type":"response.incomplete","response":{"id":"r_cf","status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":[]}}

      """
    let plainMaxTokensSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m2","delta":"BUF:partial"}

      event: response.incomplete
      data: {"type":"response.incomplete","response":{"id":"r_mt","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","id":"m2","role":"assistant","content":[{"type":"output_text","text":"BUF:partial"}]}]}}

      """
    let structuredMaxTokensSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m3","delta":"BUF:{\\"score\\":"}

      event: response.incomplete
      data: {"type":"response.incomplete","response":{"id":"r_smt","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","id":"m3","role":"assistant","content":[{"type":"output_text","text":"BUF:{\\"score\\":"}]}]}}

      """
    let strippedDeltaWithFallbackOutputTextSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m4","delta":"THOUGHT_ONLY"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_strip","status":"completed","output_text":"THOUGHT_ONLY","output":[{"type":"message","id":"m4","role":"assistant","content":[{"type":"output_text","text":"THOUGHT_ONLY"}]}]}}

      """
    let snapshotStrippedToReasoningSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_snap_strip","status":"completed","strip_snapshot_to_reasoning":true,"output":[{"type":"message","id":"m5","role":"assistant","content":[{"type":"output_text","text":"RAW_SHOULD_NOT_LEAK"}]}]}}

      """
    let incompleteToolSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m6","delta":"BUF:tool-held"}

      event: response.incomplete
      data: {"type":"response.incomplete","response":{"id":"r_it","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","id":"m6","role":"assistant","content":[{"type":"output_text","text":"BUF:tool-held"}]},{"type":"function_call","id":"fc_it","call_id":"call_it","name":"seam_echo","arguments":"{\\"text\\":\\"a\\"}"}]}}

      """
    let unfinishedImageCompletedSSE = """
      event: response.image_generation_call.partial_image
      data: {"type":"response.image_generation_call.partial_image","output_index":0,"item_id":"ig_1","partial_image_index":0,"partial_image_b64":"iVBORw0KGgo="}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":1,"item_id":"m7","delta":"BUF:img-held"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_ig","status":"completed","output":[{"type":"image_generation_call","id":"ig_1","status":"completed"},{"type":"message","id":"m7","role":"assistant","content":[{"type":"output_text","text":"BUF:img-held"}]}]}}

      """

    let transport = StubHTTPTransport([
      .stream(chunks: [Data(prematureEOFSSE.utf8)]),
      .stream(chunks: [Data(contentFilterSSE.utf8)]),
      .stream(chunks: [Data(plainMaxTokensSSE.utf8)]),
      .stream(chunks: [Data(structuredMaxTokensSSE.utf8)]),
      .stream(chunks: [Data(strippedDeltaWithFallbackOutputTextSSE.utf8)]),
      .stream(chunks: [Data(snapshotStrippedToReasoningSSE.utf8)]),
      .stream(chunks: [Data(incompleteToolSSE.utf8)]),
      .stream(chunks: [Data(unfinishedImageCompletedSSE.utf8)]),
    ])
    let model = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(execution: .init(retryPolicy: .disabled)),
      wireExtension: AnyOpenAICompatibleExtension(FlushAndStripExtension()),
    )

    // 1. Premature EOF withholds buffered text.
    var eofChunks: [String] = []
    do {
      for try await snapshot in LanguageModelSession(model: model).streamResponse(to: "EOF")
      where !snapshot.content.isEmpty {
        eofChunks.append(snapshot.content)
      }
      Issue.record("Expected responseInterrupted")
    } catch RemoteModelError.responseInterrupted {}
    #expect(eofChunks.isEmpty)

    // 2. content_filter withholds buffered text.
    var cfChunks: [String] = []
    do {
      for try await snapshot in LanguageModelSession(model: model).streamResponse(to: "Filter")
      where !snapshot.content.isEmpty {
        cfChunks.append(snapshot.content)
      }
      Issue.record("Expected guardrailViolation")
    } catch LanguageModelError.guardrailViolation {}
    #expect(cfChunks.isEmpty)

    // 3. Plain-text max_output_tokens flushes buffered partial text.
    let partialReply = try await LanguageModelSession(model: model).respond(to: "Partial")
    #expect(partialReply.content == "partial")

    // 4. Structured-output max_output_tokens withholds buffered partial JSON before ParsingError.
    var structuredSnapshots = 0
    do {
      for try await _ in LanguageModelSession(model: model).streamResponse(
        to: "Structured partial", generating: SeamBoundedScore.self,
      ) {
        structuredSnapshots += 1
      }
      Issue.record("Expected ParsingError")
    } catch is GeneratedContent.ParsingError {}
    #expect(structuredSnapshots == 0)

    // 5. Top-level output_text never resurrects stripped delta text (empty response error, reasoning preserved).
    let strippedDeltaSession = LanguageModelSession(model: model)
    var strippedDeltaChunks: [String] = []
    do {
      for try await snapshot in strippedDeltaSession.streamResponse(to: "Strip delta")
      where !snapshot.content.isEmpty {
        strippedDeltaChunks.append(snapshot.content)
      }
      Issue.record("Expected empty-response error rather than leaking output_text")
    } catch {}
    #expect(strippedDeltaChunks.isEmpty)

    // 6. Snapshot stripped to reasoning-only never leaks raw message text.
    let strippedSnapSession = LanguageModelSession(model: model)
    var strippedSnapChunks: [String] = []
    do {
      for try await snapshot in strippedSnapSession.streamResponse(to: "Strip snapshot")
      where !snapshot.content.isEmpty {
        strippedSnapChunks.append(snapshot.content)
      }
      Issue.record("Expected empty-response error rather than leaking raw snapshot text")
    } catch {}
    #expect(strippedSnapChunks.isEmpty)

    // 7. Incomplete turn with pending function_call withholds buffered text before responseInterrupted.
    var incompleteToolChunks: [String] = []
    do {
      for try await snapshot in LanguageModelSession(model: model, tools: [SeamEchoTool()])
        .streamResponse(to: "Incomplete tool")
      where !snapshot.content.isEmpty {
        incompleteToolChunks.append(snapshot.content)
      }
      Issue.record("Expected responseInterrupted for incomplete tool turn")
    } catch RemoteModelError.responseInterrupted {}
    #expect(incompleteToolChunks.isEmpty)

    // 8. Completed response with unfinished image_generation_call withholds buffered text before responseInterrupted.
    var unfinishedImageChunks: [String] = []
    do {
      for try await snapshot in LanguageModelSession(model: model).streamResponse(to: "Unfinished image")
      where !snapshot.content.isEmpty {
        unfinishedImageChunks.append(snapshot.content)
      }
      Issue.record("Expected responseInterrupted for unfinished image generation")
    } catch RemoteModelError.responseInterrupted {}
    #expect(unfinishedImageChunks.isEmpty)

    // 9. Chat extension injecting extra .text with handledMessageContent: false omits stale citation offsets.
    struct PrefixInjectingChatExtension: OpenAICompatibleExtension {
      func makeStreamExtension(wireProtocol: OpenAIWireProtocol) -> (any OpenAIStreamExtension)? {
        guard wireProtocol == .chatCompletions else { return nil }
        return PrefixInjectingChatStreamExtension()
      }
    }
    struct PrefixInjectingChatStreamExtension: OpenAIStreamExtension {
      mutating func ingest(
        payload: JSONObject, streaming: Bool, toolCalls: [OpenAIStreamToolCallDelta],
      ) -> OpenAIStreamExtensionUpdate {
        OpenAIStreamExtensionUpdate(deltas: [.text("Prefix: ")], handledMessageContent: false)
      }
    }
    let citedChatJSON =
      #"{"choices":[{"message":{"content":"Swift 6.4","annotations":[{"type":"url_citation","url_citation":{"url":"https://swift.org","title":"Swift","start_index":0,"end_index":5}}]},"finish_reason":"stop"}]}"#
    let chatTransport = StubHTTPTransport([.json(body: citedChatJSON)])
    let chatModel = OpenAIChatCompletionsModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .none, transport: chatTransport),
      wireExtension: AnyOpenAICompatibleExtension(PrefixInjectingChatExtension()),
    )
    let chatSession = LanguageModelSession(model: chatModel)
    let chatReply = try await chatSession.respond(to: "Cite")
    #expect(chatReply.content == "Prefix: Swift 6.4")
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        let citations = try chatSession.transcript.compactMap { entry -> ResponseCitations? in
          guard case .data(let dataEntry) = entry, dataEntry.contentType == ResponseCitations.contentType else {
            return nil
          }
          return try ResponseCitations(dataEntry)
        }
        try #require(citations.count == 1)
        try #require(citations[0].citations.count == 1)
        #expect(citations[0].citations[0].kind == .url(url: "https://swift.org", title: "Swift"))
        #expect(citations[0].citations[0].utf8StartIndex == nil)
        #expect(citations[0].citations[0].utf8EndIndex == nil)
      }
    #endif

    // 10. Responses extension injecting extra .text with handledMessageContent: false omits stale citation offsets
    //     and preserves injected text in the replay snapshot.
    struct PrefixInjectingResponsesExtension: OpenAICompatibleExtension {
      func makeStreamExtension(wireProtocol: OpenAIWireProtocol) -> (any OpenAIStreamExtension)? {
        guard wireProtocol == .responses else { return nil }
        return PrefixInjectingResponsesStreamExtension()
      }
    }
    struct PrefixInjectingResponsesStreamExtension: OpenAIStreamExtension {
      mutating func ingest(
        payload: JSONObject, streaming: Bool, toolCalls: [OpenAIStreamToolCallDelta],
      ) -> OpenAIStreamExtensionUpdate {
        guard payload["type"] == .string("response.output_text.delta") else { return OpenAIStreamExtensionUpdate() }
        return OpenAIStreamExtensionUpdate(deltas: [.text("Prefix: ")], handledMessageContent: false)
      }
    }
    let citedResponsesSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"m_inj","delta":"Swift 6.4"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_inj","status":"completed","output":[{"type":"message","id":"m_inj","role":"assistant","content":[{"type":"output_text","text":"Swift 6.4","annotations":[{"type":"url_citation","url":"https://swift.org","title":"Swift","start_index":0,"end_index":5}]}]}]}}

      """
    let citedResponsesTurn2 =
      #"{"id":"r_inj2","status":"completed","output":[{"type":"message","id":"m_inj2","role":"assistant","content":[{"type":"output_text","text":"OK"}]}]}"#
    let injTransport = StubHTTPTransport([
      .stream(chunks: [Data(citedResponsesSSE.utf8)]),
      .json(body: citedResponsesTurn2),
    ])
    let injModel = OpenAIResponsesModel(
      id: "gpt-5.2",
      endpoint: .openAI(authentication: .none, transport: injTransport),
      wireExtension: AnyOpenAICompatibleExtension(PrefixInjectingResponsesExtension()),
    )
    let injSession = LanguageModelSession(model: injModel)
    let injReply = try await injSession.respond(to: "Cite")
    #expect(injReply.content == "Prefix: Swift 6.4")
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        let citations = try injSession.transcript.compactMap { entry -> ResponseCitations? in
          guard case .data(let dataEntry) = entry, dataEntry.contentType == ResponseCitations.contentType else {
            return nil
          }
          return try ResponseCitations(dataEntry)
        }
        try #require(citations.count == 1)
        try #require(citations[0].citations.count == 1)
        #expect(citations[0].citations[0].kind == .url(url: "https://swift.org", title: "Swift"))
        #expect(citations[0].citations[0].utf8StartIndex == nil)
        #expect(citations[0].citations[0].utf8EndIndex == nil)
      }
    #endif
    _ = try await injSession.respond(to: "Next")
    let injTurn2Body = try TestJSON.parse(try #require(injTransport.recordedRequests[1].body))
    let injAssistant = try #require(
      injTurn2Body["input"]?.arrayValue?.first { $0["role"] == .string("assistant") }
    )
    #expect(injAssistant["content"]?[0]?["text"] == .string("Prefix: Swift 6.4"))
  }
}
