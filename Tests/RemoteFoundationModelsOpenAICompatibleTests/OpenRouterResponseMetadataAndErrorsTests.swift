import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Generable
private struct OpenRouterBoundedAnswer {
  @Guide(description: "Bounded rating", .range(1...5))
  var score: Int
}

private struct OpenRouterBoundedTool: Tool {
  let name = "rate_item"
  let description = "Rate an item from 1 to 5."

  @Generable
  struct Arguments {
    @Guide(description: "Bounded score", .range(1...5))
    var score: Int
  }

  func call(arguments: Arguments) async throws -> String {
    "{\"score\":\(arguments.score)}"
  }
}

@Suite("OpenRouter response metadata observer and unified error taxonomy")
struct OpenRouterResponseMetadataAndErrorsTests {
  @Test(
    "Chat Completions observer reports billed cost, provider, and served model in a single SSE/unary pass",
    arguments: [FixtureChunkingMode.singleByte, .splitUTF8AndCRLF],
  )
  func chatObserverSinglePassSSEAndUnary(chunking: FixtureChunkingMode) async throws {
    let trailingEmptyChoicesSSE = """
      : OPENROUTER PROCESSING

      data: {"id":"gen-1","model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"Hello "},"finish_reason":null}],"usage":null}

      data: {"id":"gen-1","model":null,"provider":null,"choices":[{"index":0,"delta":{"content":"world"},"finish_reason":"stop"}]}

      data: {"id":"gen-1","choices":[],"usage":{"prompt_tokens":20,"completion_tokens":8,"total_tokens":28,"cost":0.00145}}

      data: [DONE]

      """
    // OpenRouter SSE quirk: final usage chunk carries a non-empty `choices` array repeating `finish_reason`.
    let nonEmptyChoicesUsageSSE = """
      data: {"id":"gen-2","model":"meta-llama/llama-3.3-70b-instruct:free","provider":"Together","choices":[{"index":0,"delta":{"content":"Free reply"},"finish_reason":null}]}

      data: {"id":"gen-2","model":"meta-llama/llama-3.3-70b-instruct:free","provider":"Together","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":2,"total_tokens":12,"cost":0}}

      data: [DONE]

      """
    let unaryWithOpenRouterMetadata =
      #"{"id":"gen-3","model":"openai/gpt-5.2","provider":null,"choices":[{"message":{"content":"Unary reply"},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":4,"total_tokens":16,"cost":0.0008},"openrouter_metadata":{"endpoints":{"available":[{"provider":"Azure","selected":false},{"provider":"OpenAI","selected":true}]}}}"#
    let unaryNoMetadata =
      #"{"choices":[{"message":{"content":"Plain"},"finish_reason":"stop"}]}"#

    let transport = StubHTTPTransport([
      .stream(chunks: Fixtures.chunk(Data(trailingEmptyChoicesSSE.utf8), mode: chunking)),
      .stream(chunks: Fixtures.chunk(Data(nonEmptyChoicesUsageSSE.utf8), mode: chunking)),
      .json(body: unaryWithOpenRouterMetadata),
      .json(body: unaryNoMetadata),
    ])
    let observedMetadata = Mutex<[OpenRouter.ResponseMetadata]>([])
    let observedUsage = Mutex<[RemoteTokenUsage]>([])

    let model = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-test"),
      transport: transport,
    ).chatModel(id: OpenRouter.Router.auto.modelID) {
      $0.tokenUsageObserver = { usage in observedUsage.withLock { $0.append(usage) } }
      $0.responseMetadataObserver = { metadata in observedMetadata.withLock { $0.append(metadata) } }
    }

    let r1 = try await LanguageModelSession(model: model).respond(to: "First")
    #expect(r1.content == "Hello world")
    let r2 = try await LanguageModelSession(model: model).respond(to: "Second")
    #expect(r2.content == "Free reply")
    let r3 = try await LanguageModelSession(model: model).respond(to: "Third")
    #expect(r3.content == "Unary reply")
    let r4 = try await LanguageModelSession(model: model).respond(to: "Fourth")
    #expect(r4.content == "Plain")

    let allMeta = observedMetadata.withLock { $0 }
    try #require(allMeta.count == 3)
    #expect(
      allMeta[0]
        == OpenRouter.ResponseMetadata(
          billedCost: 0.00145,
          provider: "Anthropic",
          servedModelID: "anthropic/claude-sonnet-4",
        )
    )
    #expect(
      allMeta[1]
        == OpenRouter.ResponseMetadata(
          billedCost: 0.0,
          provider: "Together",
          servedModelID: "meta-llama/llama-3.3-70b-instruct:free",
        )
    )
    #expect(
      allMeta[2]
        == OpenRouter.ResponseMetadata(
          billedCost: 0.0008,
          provider: "OpenAI",
          servedModelID: "openai/gpt-5.2",
        )
    )
    #expect(observedUsage.withLock { $0 }.count == 3)
  }

  @Test(
    "Responses observer extracts billed cost, served model, and provider from top-level field or openrouter_metadata",
    arguments: [FixtureChunkingMode.singleByte, .splitUTF8AndCRLF],
  )
  func responsesObserverExtractsMetadata(chunking: FixtureChunkingMode) async throws {
    let sseWithSelectedEndpoint = """
      event: response.created
      data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress","model":"google/gemini-2.5-pro","usage":null}}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg_1","delta":"Hi from Responses"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","model":"google/gemini-2.5-pro","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Hi from Responses"}]}],"usage":{"input_tokens":14,"output_tokens":6,"total_tokens":20,"cost":0.0021}},"openrouter_metadata":{"endpoints":{"available":[{"provider":"Google Vertex","selected":false},{"provider":"Google AI Studio","selected":true}]}}}

      """
    let sseWithTopLevelProvider = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_2","status":"completed","model":"anthropic/claude-sonnet-4","provider":"Anthropic","output":[{"type":"message","id":"msg_2","role":"assistant","content":[{"type":"output_text","text":"Direct provider"}]}],"usage":{"input_tokens":9,"output_tokens":3,"total_tokens":12,"cost":0.0009}}}

      """
    let unaryWithAttemptsFallback =
      #"{"id":"resp_3","status":"completed","model":"openai/gpt-5.2","provider":null,"output":[{"type":"message","id":"msg_3","role":"assistant","content":[{"type":"output_text","text":"Attempts fallback"}]}],"usage":{"input_tokens":8,"output_tokens":2,"total_tokens":10,"cost":0.0004},"openrouter_metadata":{"attempts":[{"provider":"Azure","error":"timeout"},{"provider":"OpenAI","error":null}]}}"#
    let unaryWithAttemptsStatusFallback =
      #"{"id":"resp_4","status":"completed","model":"recursive/flint-v1.1:free","provider":null,"output":[{"type":"message","id":"msg_4","role":"assistant","content":[{"type":"output_text","text":"Status fallback"}]}],"usage":{"input_tokens":7,"output_tokens":2,"total_tokens":9,"cost":0},"openrouter_metadata":{"attempts":[{"provider":"Nvidia","status":502},{"provider":"Recursive","status":200},{"provider":"Decart","status":429}]}}"#

    let transport = StubHTTPTransport([
      .stream(chunks: Fixtures.chunk(Data(sseWithSelectedEndpoint.utf8), mode: chunking)),
      .stream(chunks: Fixtures.chunk(Data(sseWithTopLevelProvider.utf8), mode: chunking)),
      .json(body: unaryWithAttemptsFallback),
      .json(body: unaryWithAttemptsStatusFallback),
    ])
    let observedMetadata = Mutex<[OpenRouter.ResponseMetadata]>([])

    let model = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-test"),
      transport: transport,
    ).responsesModel(id: OpenRouter.Router.auto.modelID) {
      $0.responseMetadataObserver = { metadata in observedMetadata.withLock { $0.append(metadata) } }
    }

    _ = try await LanguageModelSession(model: model).respond(to: "One")
    _ = try await LanguageModelSession(model: model).respond(to: "Two")
    _ = try await LanguageModelSession(model: model).respond(to: "Three")
    _ = try await LanguageModelSession(model: model).respond(to: "Four")

    let allMeta = observedMetadata.withLock { $0 }
    try #require(allMeta.count == 4)
    #expect(
      allMeta[0]
        == OpenRouter.ResponseMetadata(
          billedCost: 0.0021,
          provider: "Google AI Studio",
          servedModelID: "google/gemini-2.5-pro",
        )
    )
    #expect(
      allMeta[1]
        == OpenRouter.ResponseMetadata(
          billedCost: 0.0009,
          provider: "Anthropic",
          servedModelID: "anthropic/claude-sonnet-4",
        )
    )
    #expect(
      allMeta[2]
        == OpenRouter.ResponseMetadata(
          billedCost: 0.0004,
          provider: "OpenAI",
          servedModelID: "openai/gpt-5.2",
        )
    )
    #expect(
      allMeta[3]
        == OpenRouter.ResponseMetadata(
          billedCost: 0.0,
          provider: "Recursive",
          servedModelID: "recursive/flint-v1.1:free",
        )
    )
  }

  @Test(
    "Usage and OpenRouter response metadata observers fire before GeneratedContent.ParsingError on Chat and Responses")
  func observersFireBeforeParsingError() async throws {
    let chatInvalidStructuredSSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"content":"{\\"score\\":99}"},"finish_reason":"stop"}]}

      data: {"choices":[],"usage":{"prompt_tokens":11,"completion_tokens":4,"total_tokens":15,"cost":0.00033}}

      data: [DONE]

      """
    let chatMalformedToolSSE = """
      data: {"model":"openai/gpt-5.2","provider":"OpenAI","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_bad_json","type":"function","function":{"name":"rate_item","arguments":"{\\"score\\":"}}]},"finish_reason":"tool_calls"}]}

      data: {"choices":[],"usage":{"prompt_tokens":17,"completion_tokens":5,"total_tokens":22,"cost":0.00051}}

      data: [DONE]

      """
    let responsesInvalidStructuredSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_bad_struct","status":"completed","model":"anthropic/claude-sonnet-4","provider":"Anthropic","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"{\\"score\\":99}"}]}],"usage":{"input_tokens":13,"output_tokens":6,"total_tokens":19,"cost":0.00062}}}

      """
    let responsesMalformedToolSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_bad_tool","status":"completed","model":"google/gemini-2.5-pro","output":[{"type":"function_call","id":"fc_1","call_id":"call_rbad","name":"rate_item","arguments":"[not-an-object]"}],"usage":{"input_tokens":19,"output_tokens":7,"total_tokens":26,"cost":0.00074}},"openrouter_metadata":{"endpoints":{"available":[{"provider":"Google","selected":true}]}}}

      """

    let transport = StubHTTPTransport([
      .stream(chunks: [Data(chatInvalidStructuredSSE.utf8)]),
      .stream(chunks: [Data(chatMalformedToolSSE.utf8)]),
      .stream(chunks: [Data(responsesInvalidStructuredSSE.utf8)]),
      .stream(chunks: [Data(responsesMalformedToolSSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: transport)
    let usages = Mutex<[RemoteTokenUsage]>([])
    let metas = Mutex<[OpenRouter.ResponseMetadata]>([])

    let chatModel = endpoint.chatModel(id: "anthropic/claude-sonnet-4") {
      $0.tokenUsageObserver = { usage in usages.withLock { $0.append(usage) } }
      $0.responseMetadataObserver = { meta in metas.withLock { $0.append(meta) } }
    }
    let responsesModel = endpoint.responsesModel(id: "anthropic/claude-sonnet-4") {
      $0.tokenUsageObserver = { usage in usages.withLock { $0.append(usage) } }
      $0.responseMetadataObserver = { meta in metas.withLock { $0.append(meta) } }
    }

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await LanguageModelSession(model: chatModel).respond(
        to: "Rate", generating: OpenRouterBoundedAnswer.self,
      )
    }
    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await LanguageModelSession(model: chatModel, tools: [OpenRouterBoundedTool()]).respond(to: "Rate")
    }
    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await LanguageModelSession(model: responsesModel).respond(
        to: "Rate", generating: OpenRouterBoundedAnswer.self,
      )
    }
    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await LanguageModelSession(model: responsesModel, tools: [OpenRouterBoundedTool()]).respond(to: "Rate")
    }

    let recordedUsages = usages.withLock { $0 }
    let recordedMetas = metas.withLock { $0 }
    try #require(recordedUsages.count == 4)
    try #require(recordedMetas.count == 4)

    #expect(recordedUsages[0].inputTokens == 11)
    #expect(
      recordedMetas[0] == .init(billedCost: 0.00033, provider: "Anthropic", servedModelID: "anthropic/claude-sonnet-4"))
    #expect(recordedUsages[1].inputTokens == 17)
    #expect(recordedMetas[1] == .init(billedCost: 0.00051, provider: "OpenAI", servedModelID: "openai/gpt-5.2"))
    #expect(recordedUsages[2].inputTokens == 13)
    #expect(
      recordedMetas[2] == .init(billedCost: 0.00062, provider: "Anthropic", servedModelID: "anthropic/claude-sonnet-4"))
    #expect(recordedUsages[3].inputTokens == 19)
    #expect(recordedMetas[3] == .init(billedCost: 0.00074, provider: "Google", servedModelID: "google/gemini-2.5-pro"))
  }

  @Test("An interrupted preview stream never publishes provisional usage or routing metadata")
  func interruptedImagePreview() async throws {
    let stream = """
      data: {"type":"response.created","response":{"status":"in_progress","model":"partial/model","usage":{"input_tokens":7}}}

      data: {"type":"response.image_generation_call.partial_image","output_index":0,"partial_image_b64":"AQIDBA==","output_format":"unknown"}

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(stream.utf8)])])
    let model = RemoteEndpoint.openRouter(authentication: .none, transport: transport)
      .responsesModel(id: "test/model", hostedTools: [.imageGeneration(.init(partialImages: 1))]) {
        $0.tokenUsageObserver = { _ in Issue.record("Usage is not final") }
        $0.responseMetadataObserver = { _ in Issue.record("Metadata is not final") }
      }
    await #expect {
      _ = try await LanguageModelSession(model: model).respond(to: "Draw")
    } throws: { error in
      guard case RemoteModelError.responseInterrupted = error else { return false }
      return true
    }
  }

  @Test("Failed and cancelled responses are excluded from usage and response metadata across retries")
  func excludesFailedAndCancelledResponsesFromObservers() async throws {
    let failedAttemptSSE = """
      event: response.created
      data: {"type":"response.created","response":{"id":"resp_fail","status":"in_progress","model":"failed/model","provider":"BadProvider"}}

      event: response.failed
      data: {"type":"response.failed","response":{"id":"resp_fail","status":"failed","model":"failed/model","provider":"BadProvider","error":{"code":"server_error","message":"transient failure"},"usage":{"input_tokens":999,"output_tokens":0,"total_tokens":999,"cost":9.99}}}

      """
    let retrySuccessSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_ok","status":"completed","model":"anthropic/claude-sonnet-4","provider":"Anthropic","output":[{"type":"message","id":"msg_ok","role":"assistant","content":[{"type":"output_text","text":"Recovered"}]}],"usage":{"input_tokens":10,"output_tokens":4,"total_tokens":14,"cost":0.00042}}}

      """
    let cancelledSSE = """
      event: response.created
      data: {"type":"response.created","response":{"id":"resp_cancel","status":"in_progress","model":"cancelled/model","provider":"CancelProvider"}}

      event: response.cancelled
      data: {"type":"response.cancelled","response":{"id":"resp_cancel","status":"cancelled","usage":{"input_tokens":50,"output_tokens":0,"cost":0.5}}}

      """

    let transport = StubHTTPTransport([
      .stream(chunks: [Data(failedAttemptSSE.utf8)]),
      .stream(chunks: [Data(retrySuccessSSE.utf8)]),
      .stream(chunks: [Data(cancelledSSE.utf8)]),
    ])
    let usages = Mutex<[RemoteTokenUsage]>([])
    let metas = Mutex<[OpenRouter.ResponseMetadata]>([])
    let model = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-test"),
      transport: transport,
    ).responsesModel(id: "anthropic/claude-sonnet-4") {
      $0.execution.retryPolicy = .init(maxRetries: 1)
      $0.tokenUsageObserver = { usage in usages.withLock { $0.append(usage) } }
      $0.responseMetadataObserver = { meta in metas.withLock { $0.append(meta) } }
    }

    let recovered = try await LanguageModelSession(model: model).respond(to: "Retry me")
    #expect(recovered.content == "Recovered")
    #expect(transport.recordedRequests.count == 2)

    await #expect(throws: CancellationError.self) {
      _ = try await LanguageModelSession(model: model).respond(to: "Cancel me")
    }

    // Chat Completions embedded error/failed frame also excludes usage and metadata observers.
    let chatFailedSSE = """
      data: {"model":"failed/chat-model","provider":"FailProv","choices":[{"index":0,"delta":{},"finish_reason":"error"}],"usage":{"prompt_tokens":100,"completion_tokens":0,"cost":1.23}}

      """
    let chatFailTransport = StubHTTPTransport([.stream(chunks: [Data(chatFailedSSE.utf8)])])
    let chatFailModel = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-test"),
      transport: chatFailTransport,
    ).chatModel(id: "anthropic/claude-sonnet-4") {
      $0.execution.retryPolicy = .disabled
      $0.tokenUsageObserver = { usage in usages.withLock { $0.append(usage) } }
      $0.responseMetadataObserver = { meta in metas.withLock { $0.append(meta) } }
    }
    await #expect(throws: RemoteModelError.self) {
      _ = try await LanguageModelSession(model: chatFailModel).respond(to: "Fail chat")
    }

    let recordedUsages = usages.withLock { $0 }
    let recordedMetas = metas.withLock { $0 }
    try #require(recordedUsages.count == 1)
    try #require(recordedMetas.count == 1)
    #expect(recordedUsages[0] == RemoteTokenUsage(inputTokens: 10, outputTokens: 4))
    #expect(
      recordedMetas[0]
        == OpenRouter.ResponseMetadata(
          billedCost: 0.00042,
          provider: "Anthropic",
          servedModelID: "anthropic/claude-sonnet-4",
        )
    )
  }

  @Test("Per-turn conflicts on OpenRouter Chat and Responses throw RemoteModelError.invalidRequest before auth or HTTP")
  func perTurnConflictsThrowInvalidRequestBeforeAuth() async throws {
    let authCalls = Mutex<Int>(0)
    let transport = StubHTTPTransport([])
    let endpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey {
        authCalls.withLock { $0 += 1 }
        return "sk-or-should-not-run"
      },
      transport: transport,
    )

    let chatModel = endpoint.chatModel(id: "anthropic/claude-sonnet-4")
    let responsesModel = endpoint.responsesModel(id: "anthropic/claude-sonnet-4")

    await #expect {
      _ = try await LanguageModelSession(model: chatModel).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(top: 8)),
      )
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }

    await #expect {
      _ = try await LanguageModelSession(model: responsesModel).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(probabilityThreshold: 0.9, seed: 7)),
      )
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }

    let conflictingOptions = GenerationOptions(toolCallingMode: .disallowed)

    await #expect {
      _ = try await LanguageModelSession(model: chatModel, tools: [OpenRouterBoundedTool()]).respond(
        to: "Conflict",
        options: conflictingOptions,
        metadata: OpenAIChatCompletionsModel.TurnControls(toolChoice: .required).requestMetadata,
      )
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }

    await #expect {
      _ = try await LanguageModelSession(model: responsesModel, tools: [OpenRouterBoundedTool()]).respond(
        to: "Conflict",
        options: conflictingOptions,
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .required).requestMetadata,
      )
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }

    #expect(authCalls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test(
    "Non-JSON 2xx unary bodies and corrupted tool frames preserve real HTTP status codes in incompatibleEndpoint on Chat and Responses"
  )
  func nonJSONAndCorruptedToolFramesPreserveStatusCodes() async throws {
    let chatCorruptedToolSSE = """
      data: {"model":"anthropic/claude-sonnet-4","provider":"Anthropic","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_bad","type":"function","function":{"name":"rate_item","arguments":12345}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let responsesCorruptedToolSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_corrupt","status":"completed","model":"openai/gpt-5.2","output":[{"type":"function_call","id":"fc_bad","call_id":"","name":"rate_item","arguments":"{\\"score\\":3}"}],"usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}}

      """

    let transport = StubHTTPTransport([
      .json(statusCode: 201, body: "<html>OpenRouter proxy HTML</html>"),
      .stream(statusCode: 202, chunks: [Data(chatCorruptedToolSSE.utf8)]),
      .json(statusCode: 203, body: "[1, 2, 3]"),
      .stream(statusCode: 206, chunks: [Data(responsesCorruptedToolSSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-test"), transport: transport)
    let chatModel = endpoint.chatModel(id: "anthropic/claude-sonnet-4")
    let responsesModel = endpoint.responsesModel(id: "anthropic/claude-sonnet-4")

    await #expect {
      _ = try await LanguageModelSession(model: chatModel, tools: [OpenRouterBoundedTool()]).respond(to: "HTML 201")
    } throws: { error in
      guard case RemoteModelError.incompatibleEndpoint(let statusCode, _, _) = error else { return false }
      return statusCode == 201
    }

    await #expect {
      _ = try await LanguageModelSession(model: chatModel, tools: [OpenRouterBoundedTool()]).respond(to: "Corrupt 202")
    } throws: { error in
      guard case RemoteModelError.incompatibleEndpoint(let statusCode, _, _) = error else { return false }
      return statusCode == 202
    }

    await #expect {
      _ = try await LanguageModelSession(model: responsesModel, tools: [OpenRouterBoundedTool()]).respond(
        to: "Array 203"
      )
    } throws: { error in
      guard case RemoteModelError.incompatibleEndpoint(let statusCode, _, _) = error else { return false }
      return statusCode == 203
    }

    await #expect {
      _ = try await LanguageModelSession(model: responsesModel, tools: [OpenRouterBoundedTool()]).respond(
        to: "Corrupt 206"
      )
    } throws: { error in
      guard case RemoteModelError.incompatibleEndpoint(let statusCode, _, _) = error else { return false }
      return statusCode == 206
    }
  }

  @Test("Keyless Executor.Configuration excludes responseMetadataObserver on both Chat and Responses")
  func executorConfigurationExcludesResponseMetadataObserver() {
    let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-keyless"))

    let chatWithObserver = endpoint.chatModel(id: "anthropic/claude-sonnet-4") {
      $0.openRouter.provider = .init(zdr: true)
      $0.tokenUsageObserver = { _ in }
      $0.responseMetadataObserver = { _ in }
    }
    let chatWithoutObserver = endpoint.chatModel(id: "anthropic/claude-sonnet-4") {
      $0.openRouter.provider = .init(zdr: true)
    }
    #expect(chatWithObserver.executorConfiguration == chatWithoutObserver.executorConfiguration)
    #expect(Set([chatWithObserver.executorConfiguration, chatWithoutObserver.executorConfiguration]).count == 1)

    let responsesWithObserver = endpoint.responsesModel(id: "anthropic/claude-sonnet-4") {
      $0.openRouter.provider = .init(zdr: true)
      $0.tokenUsageObserver = { _ in }
      $0.responseMetadataObserver = { _ in }
    }
    let responsesWithoutObserver = endpoint.responsesModel(id: "anthropic/claude-sonnet-4") {
      $0.openRouter.provider = .init(zdr: true)
    }
    #expect(responsesWithObserver.executorConfiguration == responsesWithoutObserver.executorConfiguration)
    #expect(
      Set([responsesWithObserver.executorConfiguration, responsesWithoutObserver.executorConfiguration]).count == 1)
  }

  @Test(
    "OpenRouter Responses requests X-OpenRouter-Metadata: enabled based on post-configure observer state without affecting listModels"
  )
  func responsesObserverOptInMetadataHeader() async throws {
    let okSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_hdr","status":"completed","model":"openai/gpt-5.2","output":[{"type":"message","id":"m_1","role":"assistant","content":[{"type":"output_text","text":"OK"}]}],"usage":{"input_tokens":4,"output_tokens":2,"total_tokens":6,"cost":0.0001}},"openrouter_metadata":{"endpoints":{"available":[{"provider":"OpenAI","selected":true}]}}}

      """
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"openai/gpt-5.2"}]}"#),
      .json(body: #"{"data":[{"id":"openai/gpt-5.2"}]}"#),
      .stream(chunks: [Data(okSSE.utf8)]),
      .stream(chunks: [Data(okSSE.utf8)]),
      .stream(chunks: [Data(okSSE.utf8)]),
      .stream(chunks: [Data(okSSE.utf8)]),
      .stream(chunks: [Data(okSSE.utf8)]),
      .stream(chunks: [Data(okSSE.utf8)]),
    ])
    let baseEndpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-meta"), transport: transport)
    _ = try await baseEndpoint.listModels(retryPolicy: .disabled)

    let withObserver = baseEndpoint.responsesModel(id: "openai/gpt-5.2") {
      $0.responseMetadataObserver = { _ in }
    }
    // Subsequent `baseEndpoint.listModels()` and models created without an observer stay clean.
    _ = try await baseEndpoint.listModels(retryPolicy: .disabled)
    let reusedWithoutObserver = baseEndpoint.responsesModel(id: "openai/gpt-5.2")

    // Setting and clearing `responseMetadataObserver` inside `configure` omits the header and observer.
    let clearedObserverCalls = Mutex<Int>(0)
    let clearedObserver = baseEndpoint.responsesModel(id: "openai/gpt-5.2") {
      $0.responseMetadataObserver = { _ in clearedObserverCalls.withLock { $0 += 1 } }
      $0.responseMetadataObserver = nil
    }

    // Conditionally attaching `responseMetadataObserver` inside `configure` controls the header post-configure.
    let conditionalCalls = Mutex<Int>(0)
    func makeConditionalModel(shouldObserve: Bool) -> OpenAIResponsesModel {
      baseEndpoint.responsesModel(id: "openai/gpt-5.2") {
        if shouldObserve {
          $0.responseMetadataObserver = { _ in conditionalCalls.withLock { $0 += 1 } }
        }
      }
    }
    let conditionallyEnabled = makeConditionalModel(shouldObserve: true)
    let conditionallyDisabled = makeConditionalModel(shouldObserve: false)

    let explicitlyDisabledEndpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-meta"),
      extraHeaders: ["x-openrouter-metadata": "disabled"],
      transport: transport,
    )
    let overriddenObserver = explicitlyDisabledEndpoint.responsesModel(id: "openai/gpt-5.2") {
      $0.responseMetadataObserver = { _ in }
    }

    _ = try await LanguageModelSession(model: withObserver).respond(to: "One")
    _ = try await LanguageModelSession(model: reusedWithoutObserver).respond(to: "Two")
    _ = try await LanguageModelSession(model: clearedObserver).respond(to: "Three")
    _ = try await LanguageModelSession(model: conditionallyEnabled).respond(to: "Four")
    _ = try await LanguageModelSession(model: conditionallyDisabled).respond(to: "Five")
    _ = try await LanguageModelSession(model: overriddenObserver).respond(to: "Six")

    try #require(transport.recordedRequests.count == 8)
    #expect(transport.recordedRequests[0].headers["X-OpenRouter-Metadata"] == nil)
    #expect(transport.recordedRequests[1].headers["X-OpenRouter-Metadata"] == nil)
    #expect(transport.recordedRequests[2].headers["X-OpenRouter-Metadata"] == "enabled")
    #expect(transport.recordedRequests[3].headers["X-OpenRouter-Metadata"] == nil)
    #expect(transport.recordedRequests[4].headers["X-OpenRouter-Metadata"] == nil)
    #expect(transport.recordedRequests[5].headers["X-OpenRouter-Metadata"] == "enabled")
    #expect(transport.recordedRequests[6].headers["X-OpenRouter-Metadata"] == nil)
    #expect(transport.recordedRequests[7].headers["x-openrouter-metadata"] == "disabled")
    #expect(transport.recordedRequests[7].headers["X-OpenRouter-Metadata"] == nil)
    #expect(clearedObserverCalls.withLock { $0 } == 0)
    #expect(conditionalCalls.withLock { $0 } == 1)
  }
}
