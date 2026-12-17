import Foundation
import FoundationModels
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Generable
private struct WeatherArguments {
  @Guide(description: "City name")
  var city: String

  @Guide(description: "Temperature unit")
  var unit: String
}

@Generable
private struct ConstrainedForecastArguments {
  @Guide(description: "Number of forecast days", .range(1...7))
  var days: Int
}

private final class ForecastCallCounter: Sendable {
  private let storage = Mutex<Int>(0)

  func increment() {
    storage.withLock { $0 += 1 }
  }

  var count: Int {
    storage.withLock { $0 }
  }
}

private struct ForecastTool: Tool {
  let name = "get_forecast"
  let description = "Fetch multi-day forecast"
  let counter: ForecastCallCounter

  init(counter: ForecastCallCounter = ForecastCallCounter()) {
    self.counter = counter
  }

  func call(arguments: ConstrainedForecastArguments) async throws -> String {
    counter.increment()
    return "\(arguments.days)-day forecast: clear"
  }
}

private final class WeatherCallRecorder: Sendable {
  private let storage = Mutex<[WeatherArguments]>([])

  func record(_ args: WeatherArguments) {
    storage.withLock { $0.append(args) }
  }

  var calls: [WeatherArguments] {
    storage.withLock { $0 }
  }
}

private struct GetWeatherTool: Tool {
  let name = "get_weather"
  let description = "Return the current weather for a city."
  let recorder: WeatherCallRecorder

  init(recorder: WeatherCallRecorder = WeatherCallRecorder()) {
    self.recorder = recorder
  }

  func call(arguments: WeatherArguments) async throws -> String {
    recorder.record(arguments)
    return #"{"city":"\#(arguments.city)","temp":22,"unit":"\#(arguments.unit)"}"#
  }
}

@Suite("GeminiInteractions Tools, Pure-Signature Thought Replay & Transcript Hygiene")
struct GeminiInteractionsToolsAndReasoningTests {
  @Test(
    "Replays pure-signature thought verbatim across tool rounds, parses multi-chunk arguments_delta, and attaches pure-tool usage"
  )
  func multiRoundToolCallWithPureSignatureThought() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(
        named: "gemini-pure-signature-tool-call.sse",
        chunking: .singleByte,
      ),
      try StubHTTPResponse.sseFixture(
        named: "gemini-tool-final-answer.sse",
        chunking: .splitUTF8AndCRLF,
      ),
    ])

    let recorder = WeatherCallRecorder()
    let tool = GetWeatherTool(recorder: recorder)
    let model = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
    )
    let session = LanguageModelSession(
      model: model,
      tools: [tool],
      instructions: "Use tools when needed.",
    )

    let response = try await session.respond(to: Prompt("What is the weather in Tokyo?"))
    #expect(response.content == "Tokyo is 22C and sunny.")

    // Multi-chunk arguments_delta parsed cleanly into tool arguments
    let invocations = recorder.calls
    #expect(invocations.count == 1)
    #expect(invocations[0].city == "Tokyo")
    #expect(invocations[0].unit == "celsius")

    // Verify pure-signature thought (empty summary) was preserved in Transcript.Entry.reasoning
    var reasoningSignatures: [String] = []
    var responseCount = 0
    for entry in session.transcript {
      switch entry {
      case .reasoning(let reasoning):
        if let sig = reasoning.signature, let str = String(data: sig, encoding: .utf8) {
          reasoningSignatures.append(str)
        }
      case .response:
        responseCount += 1
      default:
        break
      }
    }
    #expect(reasoningSignatures.contains("PURE_SIG_ROUND_1_XYZ=="))
    #expect(reasoningSignatures.contains("SIG_ROUND_2_SEEDED"))
    // Pure tool turn (Round 1) must NOT create a spurious empty .response entry
    #expect(responseCount == 1)

    // Verify usage reporting across Round 1 (requires_action -> .toolCalls) and Round 2 (.response)
    #expect(session.usage.input.totalTokenCount == 230)
    #expect(session.usage.input.cachedTokenCount == 70)
    #expect(session.usage.output.totalTokenCount == 95)
    #expect(session.usage.output.reasoningTokenCount == 63)
    // Per-response usage on final turn reflects Round 2 (150 in, 60 cached, 12 + 18 = 30 out, 18 reasoning)
    #expect(response.usage.input.totalTokenCount == 150)
    #expect(response.usage.input.cachedTokenCount == 60)
    #expect(response.usage.output.totalTokenCount == 30)
    #expect(response.usage.output.reasoningTokenCount == 18)

    // Verify Round 1 & Round 2 wire payloads
    #expect(transport.recordedRequests.count == 2)
    let req1Body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let req2Body = try JSONObject.parse(try #require(transport.recordedRequests[1].body))

    // Full active tools re-sent every turn, never with `strict` or `parallel_tool_calls`
    for body in [req1Body, req2Body] {
      #expect(body["system_instruction"] == .string("Use tools when needed."))
      #expect(body["parallel_tool_calls"] == nil)
      let tools = try #require(body["tools"]?.arrayValue)
      #expect(tools.count == 1)
      let toolObj = try #require(tools[0].objectValue)
      #expect(toolObj["type"] == .string("function"))
      #expect(toolObj["name"] == .string("get_weather"))
      #expect(toolObj["strict"] == nil)
      let gc = try #require(body["generation_config"]?.objectValue)
      #expect(gc["tool_choice"] == .string("auto"))
      #expect(gc["stream_function_call_arguments"] == nil)
      #expect(body["tool_choice"] == nil)
    }

    // Round 2 input must replay current-turn pure-signature thought verbatim + function_call object + function_result array
    let req2Input = try #require(req2Body["input"]?.arrayValue)
    let stepTypes = req2Input.compactMap { $0["type"]?.stringValue }
    #expect(stepTypes == ["user_input", "thought", "function_call", "function_result"])

    let replayedThought = try #require(req2Input[1].objectValue)
    #expect(replayedThought["signature"] == .string("PURE_SIG_ROUND_1_XYZ=="))

    let replayedCall = try #require(req2Input[2].objectValue)
    #expect(replayedCall["id"] == .string("call_weather_1"))
    #expect(replayedCall["name"] == .string("get_weather"))
    let replayedArgs = try #require(replayedCall["arguments"]?.objectValue)
    #expect(replayedArgs["city"] == .string("Tokyo"))
    #expect(replayedArgs["unit"] == .string("celsius"))

    let replayedResult = try #require(req2Input[3].objectValue)
    #expect(replayedResult["call_id"] == .string("call_weather_1"))
    #expect(replayedResult["name"] == .string("get_weather"))
    let resultBlocks = try #require(replayedResult["result"]?.arrayValue)
    #expect(resultBlocks.count == 1)
    #expect(resultBlocks[0]["type"] == .string("text"))
    #expect(resultBlocks[0]["text"]?.stringValue?.contains("Tokyo") == true)
  }

  @Test("Prunes prior-turn thoughts by default and replays them only when replaysPriorTurnReasoning is true")
  func priorTurnThoughtPruning() async throws {
    // Default: replaysPriorTurnReasoning == false
    let transportPruned = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])
    let modelPruned = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(replaysPriorTurnReasoning: false),
      transport: transportPruned,
    )
    let sessionPruned = LanguageModelSession(model: modelPruned)
    _ = try await sessionPruned.respond(to: Prompt("Turn 1"))
    _ = try await sessionPruned.respond(to: Prompt("Turn 2"))

    let turn2BodyPruned = try JSONObject.parse(try #require(transportPruned.recordedRequests[1].body))
    let prunedTypes = try #require(turn2BodyPruned["input"]?.arrayValue).compactMap { $0["type"]?.stringValue }
    #expect(prunedTypes == ["user_input", "model_output", "user_input"])

    // Opt-in: replaysPriorTurnReasoning == true
    let transportKept = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])
    let modelKept = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(replaysPriorTurnReasoning: true),
      transport: transportKept,
    )
    let sessionKept = LanguageModelSession(model: modelKept)
    _ = try await sessionKept.respond(to: Prompt("Turn 1"))
    _ = try await sessionKept.respond(to: Prompt("Turn 2"))

    let turn2BodyKept = try JSONObject.parse(try #require(transportKept.recordedRequests[1].body))
    let keptSteps = try #require(turn2BodyKept["input"]?.arrayValue)
    let keptTypes = keptSteps.compactMap { $0["type"]?.stringValue }
    #expect(keptTypes == ["user_input", "thought", "model_output", "user_input"])
    #expect(keptSteps[1]["signature"] == .string("SIG_TEXT_001"))
  }

  @Test("Maps ToolCallingMode .disallowed, .allowed, and .required inside generation_config")
  func mapsToolCallingModes() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])
    let model = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [GetWeatherTool()])

    var disallowedOptions = GenerationOptions()
    disallowedOptions.toolCallingMode = .disallowed
    _ = try await session.respond(to: Prompt("No tools"), options: disallowedOptions)

    var allowedOptions = GenerationOptions()
    allowedOptions.toolCallingMode = .allowed
    _ = try await session.respond(to: Prompt("Allowed tools"), options: allowedOptions)

    var requiredOptions = GenerationOptions()
    requiredOptions.toolCallingMode = .required
    _ = try await session.respond(to: Prompt("Required tools"), options: requiredOptions)

    #expect(transport.recordedRequests.count == 3)

    // 1. .disallowed -> omit BOTH tools & tool_choice
    let bodyDisallowed = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    #expect(bodyDisallowed["tools"] == nil)
    #expect(bodyDisallowed["generation_config"]?["tool_choice"] == nil)

    // 2. .allowed -> tools present, generation_config.tool_choice == "auto"
    let bodyAllowed = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    #expect(bodyAllowed["tools"]?.arrayValue?.count == 1)
    #expect(bodyAllowed["generation_config"]?["tool_choice"] == .string("auto"))

    // 3. .required -> tools present, generation_config.tool_choice == "any"
    let bodyRequired = try JSONObject.parse(try #require(transport.recordedRequests[2].body))
    #expect(bodyRequired["tools"]?.arrayValue?.count == 1)
    #expect(bodyRequired["generation_config"]?["tool_choice"] == .string("any"))
  }

  @Test("Isolates foreign canonicalOrigin reasoning and prunes orphaned tool calls/outputs via ToolPairing")
  func canonicalOriginIsolationAndToolPairing() async throws {
    let foreignMeta = try GeneratedContent(
      json: """
        {
          "origin": "https://other.example.com/v1beta/interactions|gemini-interactions|other-model",
          "turn": "turn-foreign",
          "steps": [{"at": 0, "step": {"type": "thought", "signature": "FOREIGN_SIG"}}]
        }
        """)
    let pairedArgs = try GeneratedContent(json: #"{"city":"Osaka","unit":"celsius"}"#)
    let orphanArgs = try GeneratedContent(json: #"{"city":"Lost","unit":"celsius"}"#)

    let transcript = Transcript(entries: [
      .prompt(.init(segments: [.text(.init(content: "Check Osaka"))])),
      .reasoning(
        .init(
          metadata: ["gemini.steps": foreignMeta],
          segments: [.text(.init(content: "Foreign thought"))],
          signature: Data("FOREIGN_SIG".utf8),
        )),
      .toolCalls(
        Transcript.ToolCalls([
          Transcript.ToolCall(id: "call_good", toolName: "get_weather", arguments: pairedArgs),
          Transcript.ToolCall(id: "call_orphan", toolName: "get_weather", arguments: orphanArgs),
        ])),
      .toolOutput(
        Transcript.ToolOutput(
          id: "call_good",
          toolName: "get_weather",
          segments: [.text(.init(content: "20C"))],
        )),
      .toolOutput(
        Transcript.ToolOutput(
          id: "output_orphan",
          toolName: "get_weather",
          segments: [.text(.init(content: "orphan output"))],
        )),
    ])

    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole)
    ])
    let model = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(replaysPriorTurnReasoning: true),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, transcript: transcript)
    _ = try await session.respond(to: Prompt("Summarize"))

    let body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let inputSteps = try #require(body["input"]?.arrayValue)
    let types = inputSteps.compactMap { $0["type"]?.stringValue }
    // Foreign thought dropped, orphan call dropped, orphan output dropped
    #expect(types == ["user_input", "function_call", "function_result", "user_input"])
    #expect(inputSteps[1]["id"] == .string("call_good"))
    #expect(inputSteps[2]["call_id"] == .string("call_good"))
  }

  @Test("Accepts step.start-seeded function_call arguments object when no arguments_delta arrives")
  func stepStartSeededFunctionCallArguments() async throws {
    let seededToolSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_seeded","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call_paris","name":"get_weather","arguments":{"city":"Paris","unit":"celsius"}}}

      event: step.stop
      data: {"event_type":"step.stop","index":0}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_seeded","status":"requires_action","usage":{"total_input_tokens":30,"total_output_tokens":10,"total_thought_tokens":0}}}

      data: [DONE]

      """

    let transport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(seededToolSSE.utf8)],
      ),
      try StubHTTPResponse.sseFixture(named: "gemini-tool-final-answer.sse", chunking: .whole),
    ])

    let recorder = WeatherCallRecorder()
    let model = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [GetWeatherTool(recorder: recorder)])
    let response = try await session.respond(to: Prompt("Weather in Paris"))
    #expect(response.content == "Tokyo is 22C and sunny.")
    let calls = recorder.calls
    #expect(calls.count == 1)
    #expect(calls[0].city == "Paris")
    #expect(calls[0].unit == "celsius")
  }

  @Test("Explicit schemaEncoding .portable encodes tool parameter schemas and still validates out-of-range arguments")
  func explicitPortableToolSchemaAndClientValidation() async throws {
    let toolCallSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_tool_port","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call_fc1","name":"get_forecast","arguments":{"days":3}}}

      event: step.stop
      data: {"event_type":"step.stop","index":0}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_tool_port","status":"requires_action","usage":{"total_input_tokens":20,"total_output_tokens":8,"total_thought_tokens":0}}}

      data: [DONE]

      """

    let transport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(toolCallSSE.utf8)],
      ),
      try StubHTTPResponse.sseFixture(named: "gemini-tool-final-answer.sse", chunking: .whole),
    ])

    let model = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(schemaEncoding: .portable),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool()])
    let response = try await session.respond(to: Prompt("3 day forecast"))
    #expect(response.content == "Tokyo is 22C and sunny.")
    #expect(transport.recordedRequests.count == 2)

    let req1 = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    #expect(req1["tools"]?[0]?["parameters"]?["properties"]?["days"]?["minimum"] == nil)
    #expect(req1["tools"]?[0]?["parameters"]?["properties"]?["days"]?["maximum"] == nil)
    let daysDesc = try #require(req1["tools"]?[0]?["parameters"]?["properties"]?["days"]?["description"]?.stringValue)
    #expect(daysDesc.contains("1"))
    #expect(daysDesc.contains("7"))

    // Out-of-range tool arguments returned under `.portable` must still be rejected before invoking the tool.
    let outOfRangeToolSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_tool_oob","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call_fc_bad","name":"get_forecast","arguments":{"days":100}}}

      event: step.stop
      data: {"event_type":"step.stop","index":0}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_tool_oob","status":"requires_action","usage":{"total_input_tokens":20,"total_output_tokens":8,"total_thought_tokens":0}}}

      data: [DONE]

      """
    let oobCounter = ForecastCallCounter()
    let oobTransport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(outOfRangeToolSSE.utf8)],
      )
    ])
    let oobModel = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(schemaEncoding: .portable),
      transport: oobTransport,
    )
    let oobSession = LanguageModelSession(model: oobModel, tools: [ForecastTool(counter: oobCounter)])
    do {
      _ = try await oobSession.respond(to: Prompt("100 day forecast"))
      Issue.record("Expected GeneratedContent.ParsingError for out-of-range tool arguments")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains("100"))
      #expect(error.debugDescription.contains("days"))
    }
    #expect(oobCounter.count == 0)
  }
}
