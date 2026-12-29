import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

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

@Generable
private struct OptionalForecastArguments {
  var timeZone: String?
}

private struct OptionalForecastTool: Tool {
  let name = "get_forecast"
  let description = "Fetch a forecast"
  let counter: ForecastCallCounter

  func call(arguments: OptionalForecastArguments) async throws -> String {
    counter.increment()
    return "Clear"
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
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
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
    let req1Body = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let req2Body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))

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

  @Test("Stateless replay retains prior thought steps in order, but not across API versions")
  func priorTurnThoughtReplay() async throws {
    let seed = #"{"type":"text","text":"Seed","id":"start"}"#
    let first = #"{"type":"text","text":"First","id":"one"}"#
    let image = #"{"type":"image","mime_type":"image/png","data":"AQID"}"#
    let second = #"{"type":"text","text":"Second","id":"two"}"#
    let events = """
      data: {"event_type":"step.start","index":0,"step":{"type":"thought","summary":[\(seed)]}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":\(first)}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":\(image)}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":\(second)}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":"SIG_TEXT_001"}}

      data: {"event_type":"step.stop","index":0}

      data: {"event_type":"step.start","index":1,"step":{"type":"model_output","content":[{"type":"text","text":"OK"}]}}

      data: {"event_type":"step.stop","index":1}

      data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
    )
    let session = LanguageModelSession(model: model)
    try await session.respond(to: "Turn 1")
    let history = session.transcript
    let visible = history.compactMap { entry -> String? in
      guard case .reasoning(let thought) = entry else { return nil }
      return thought.segments.compactMap { segment -> String? in
        if case .text(let text) = segment { return text.content }
        return nil
      }.joined()
    }
    #expect(visible == ["SeedFirstSecond"])
    try await session.respond(to: "Turn 2")
    let stable = RemoteEndpoint.gemini(apiVersion: .v1, authentication: .none, transport: transport).interactionsModel(
      id: model.id,
      support: .init(capabilities: [.reasoning]),
    )
    try await LanguageModelSession(model: stable, transcript: history).respond(to: "Turn 2")

    let restricted = RemoteEndpoint.gemini(
      authentication: .apiKey {
        Issue.record("A disallowed image in replay must fail before authentication")
        throw CancellationError()
      },
      transport: transport,
    )
    let blocked = restricted.interactionsModel(id: model.id, support: stable.support)
    do {
      try await LanguageModelSession(model: blocked, transcript: history).respond(to: "Turn 2")
      Issue.record("Expected the thought image to prevent replay")
    } catch LanguageModelError.unsupportedTranscriptContent(let details) {
      guard case .reasoning = details.unsupportedContent.first else {
        Issue.record("Expected the thought containing the disallowed image")
        return
      }
    }

    let requests = transport.recordedRequests
    try #require(requests.count == 3)
    let same = try TestJSON.parse(try #require(requests[1].body))
    let steps = try #require(same["input"]?.arrayValue)
    #expect(steps.compactMap { $0["type"]?.stringValue } == ["user_input", "thought", "model_output", "user_input"])
    #expect(steps[1]["signature"] == .string("SIG_TEXT_001"))
    let expected = try [seed, first, image, second].map { try TestJSON.parse(Data($0.utf8)) }
    #expect(steps[1]["summary"]?.arrayValue == expected)
    let other = try TestJSON.parse(try #require(requests[2].body))
    let otherSteps = try #require(other["input"]?.arrayValue)
    #expect(otherSteps.compactMap { $0["type"]?.stringValue } == ["user_input", "model_output", "user_input"])
  }

  @Test("Signed and unsigned Gemini thoughts replay their original URIs", arguments: [true, false])
  func replayThoughtURI(signed: Bool) async throws {
    let uri = "https://cdn.example.test/image?part=A%2BB#figure"
    let signature = signed ? #""signed""# : "null"
    let events = """
      data: {"event_type":"step.start","index":0,"step":{"type":"thought"}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"image","uri":"\(uri)"}}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":\(signature)}}

      data: {"event_type":"step.stop","index":0}

      data: {"event_type":"step.start","index":1,"step":{"type":"model_output","content":[{"type":"text","text":"OK"}]}}

      data: {"event_type":"interaction.completed","interaction":{"status":"completed","usage":{"total_input_tokens":7}}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]), try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let usage = Mutex<[Int]>([])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: { $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } } },
    )
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "First")
    #expect(answer.content == "OK")
    #expect(usage.withLock { $0 } == [7])
    try await session.respond(to: "Next")
    let next = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let thought = try #require(next["input"]?.arrayValue?.first { $0["type"] == .string("thought") })
    #expect(thought["summary"]?[0]?["uri"] == .string(uri))
    #expect(thought["signature"]?.stringValue == (signed ? "signed" : nil))
  }

  @Test("Only requests preview argument fragments when functions are active for this turn")
  func mapsToolCallingModes() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(functionCallArguments: .streamingPreview) },
    )
    let session = LanguageModelSession(model: model, tools: [GetWeatherTool()])

    var disallowedOptions = GenerationOptions()
    disallowedOptions.toolCallingMode = .disallowed
    try await session.respond(to: Prompt("No tools"), options: disallowedOptions)

    var allowedOptions = GenerationOptions()
    allowedOptions.toolCallingMode = .allowed
    try await session.respond(to: Prompt("Allowed tools"), options: allowedOptions)

    var requiredOptions = GenerationOptions()
    requiredOptions.toolCallingMode = .required
    try await session.respond(to: Prompt("Required tools"), options: requiredOptions)

    #expect(transport.recordedRequests.count == 3)

    // 1. .disallowed -> omit BOTH tools & tool_choice
    let bodyDisallowed = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(bodyDisallowed["tools"] == nil)
    #expect(bodyDisallowed["generation_config"]?["tool_choice"] == nil)
    #expect(bodyDisallowed["generation_config"]?["stream_function_call_arguments"] == nil)

    // 2. .allowed -> tools present, generation_config.tool_choice == "auto"
    let bodyAllowed = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(bodyAllowed["tools"]?.arrayValue?.count == 1)
    #expect(bodyAllowed["generation_config"]?["tool_choice"] == .string("auto"))
    #expect(bodyAllowed["generation_config"]?["stream_function_call_arguments"] == .bool(true))

    // 3. .required -> tools present, generation_config.tool_choice == "any"
    let bodyRequired = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    #expect(bodyRequired["tools"]?.arrayValue?.count == 1)
    #expect(bodyRequired["generation_config"]?["tool_choice"] == .string("any"))
    #expect(bodyRequired["generation_config"]?["stream_function_call_arguments"] == .bool(true))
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
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
    )
    let session = LanguageModelSession(model: model, transcript: transcript)
    try await session.respond(to: Prompt("Summarize"))

    let body = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let inputSteps = try #require(body["input"]?.arrayValue)
    let types = inputSteps.compactMap { $0["type"]?.stringValue }
    // Foreign thought dropped, orphan call dropped, orphan output dropped
    #expect(types == ["user_input", "function_call", "function_result", "user_input"])
    #expect(inputSteps[1]["id"] == .string("call_good"))
    #expect(inputSteps[2]["call_id"] == .string("call_good"))
  }

  @Test("A signed thought retains the structure of its seeded summary during tool replay")
  func signedThoughtBlocks() async throws {
    let summary = #"[{"type":"text","text":"One","id":"first"},{"type":"text","text":"Two","id":"second"}]"#
    let first =
      #"{"status":"requires_action","steps":[{"type":"thought","signature":"signed","summary":\#(summary)},{"type":"function_call","id":"c","name":"get_forecast","arguments":{"days":2}}]}"#
    let transport = StubHTTPTransport([.json(body: first), try .sseFixture(named: "gemini-tool-final-answer.sse")])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test"
    )
    try await LanguageModelSession(model: model, tools: [ForecastTool()]).respond(to: "Weather")
    try #require(transport.recordedRequests.count == 2)
    let next = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let thought = try #require(next["input"]?.arrayValue?.first { $0["type"] == .string("thought") })
    #expect(thought["signature"] == .string("signed"))
    #expect(try thought["summary"] == TestJSON.parse(Data(summary.utf8)))
  }

  @Test("Seeded tool arguments ignore extra fields for typed calls but retain them in history and replay")
  func stepStartSeededFunctionCallArguments() async throws {
    let seededToolSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_seeded","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call_paris","name":"get_weather","arguments":{"city":"Paris","unit":"celsius","extra":true}}}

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
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
    )
    let session = LanguageModelSession(model: model, tools: [GetWeatherTool(recorder: recorder)])
    let response = try await session.respond(to: Prompt("Weather in Paris"))
    #expect(response.content == "Tokyo is 22C and sunny.")
    let calls = recorder.calls
    #expect(calls.count == 1)
    #expect(calls[0].city == "Paris")
    #expect(calls[0].unit == "celsius")

    let recorded = session.transcript.compactMap { entry -> Transcript.ToolCall? in
      guard case .toolCalls(let calls) = entry else { return nil }
      return calls.first
    }
    let call = try #require(recorded.first)
    let raw = try TestJSON.parse(Data(call.arguments.jsonString.utf8))
    #expect(raw["extra"] == .bool(true))
    let next = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let replay = try #require(next["input"]?.arrayValue?.first { $0["type"] == .string("function_call") })
    #expect(replay["arguments"] == raw)
  }

  @Test("Gemini tool parameters retain numeric bounds")
  func toolSchemaBounds() async throws {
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

    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool()])
    let response = try await session.respond(to: Prompt("3 day forecast"))
    #expect(response.content == "Tokyo is 22C and sunny.")
    #expect(transport.recordedRequests.count == 2)

    let req1 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let days = try #require(req1["tools"]?[0]?["parameters"]?["properties"]?["days"]?.objectValue)
    #expect(days["minimum"] == .integer(1))
    #expect(days["maximum"] == .integer(7))
    #expect(days["description"] == .string("Number of forecast days"))
  }

  @Test(
    "Malformed Gemini arguments cannot become a valid empty call", arguments: [true, false], ["[1]", "null", "\"\""],
  )
  func invalidToolEnvelope(streaming: Bool, arguments: String) async throws {
    let step = #"{"type":"function_call","id":"call","name":"get_forecast","arguments":\#(arguments)}"#
    let result = #""status":"requires_action","usage":{"total_input_tokens":20}"#
    let sse = """
      data: {"event_type":"step.start","index":0,"step":\(step)}

      data: {"event_type":"interaction.completed","interaction":{\(result)}}

      """
    let response: StubHTTPResponse =
      streaming
      ? .stream(chunks: [Data(sse.utf8)])
      : .json(body: #"{\#(result),"steps":[\#(step)]}"#)
    let transport = StubHTTPTransport([response, try .sseFixture(named: "gemini-text-streaming.sse")])
    let calls = ForecastCallCounter()
    let usage = Mutex<[Int]>([])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: { $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } } },
    )
    let session = LanguageModelSession(model: model, tools: [OptionalForecastTool(counter: calls)])
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await session.respond(to: "Weather")
    }
    #expect(calls.count == 0)
    #expect(usage.withLock { $0 } == [20])
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Empty argument deltas cannot stand in for an object", arguments: ["null", "\"\""])
  func emptyArgumentDelta(_ fragment: String) async throws {
    let sse = """
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call","name":"get_forecast"}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"arguments_delta","arguments":\(fragment)}}

      data: {"event_type":"interaction.completed","interaction":{"status":"requires_action"}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let counter = ForecastCallCounter()
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test"
    )
    let session = LanguageModelSession(model: model, tools: [OptionalForecastTool(counter: counter)])
    await #expect(throws: GeneratedContent.ParsingError.self) { try await session.respond(to: "Weather") }
    #expect(counter.count == 0)
  }

  @Test("Non-string Gemini arguments_delta and missing tool name throw incompatibleEndpoint with HTTP status")
  func wireCorruptedGeminiToolFrames() async throws {
    let nonStringDeltaSSE = """
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call","name":"get_forecast"}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"arguments_delta","arguments":{"days":2}}}

      data: {"event_type":"interaction.completed","interaction":{"status":"requires_action","usage":{"total_input_tokens":15}}}

      """
    let missingNameSSE = """
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call","arguments":{"days":2}}}

      data: {"event_type":"interaction.completed","interaction":{"status":"requires_action","usage":{"total_input_tokens":15}}}

      """
    let whitespaceNameSSE = """
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call","name":"   ","arguments":{"days":2}}}

      data: {"event_type":"interaction.completed","interaction":{"status":"requires_action","usage":{"total_input_tokens":15}}}

      """
    for sse in [nonStringDeltaSSE, missingNameSSE, whitespaceNameSSE] {
      let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
      let usage = Mutex<[Int]>([])
      let counter = ForecastCallCounter()
      let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
        id: "test",
        configure: { $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } } },
      )
      do {
        try await LanguageModelSession(model: model, tools: [OptionalForecastTool(counter: counter)]).respond(
          to: "Weather"
        )
        Issue.record("Expected incompatibleEndpoint")
      } catch RemoteModelError.incompatibleEndpoint(let status, _, _) {
        #expect(status == 200)
      }
      #expect(counter.count == 0)
      #expect(usage.withLock { $0 } == [15])
    }
  }

  @Test(
    "An unsuccessful outer Gemini status suppresses usage even after a tool validation error",
    arguments: ["failed", "cancelled"],
  )
  func unsuccessfulOuterStatus(_ status: String) async throws {
    let sse = """
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","name":"get_forecast","arguments":{"days":100}}}

      data: {"event_type":"step.stop","index":0}

      data: {"event_type":"interaction.completed","status":"\(status)","code":503,"interaction":{"usage":{"total_input_tokens":20}}}

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
    let usage = Mutex<[Int]>([])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .disabled))
        $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } }
      },
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool()])
    if status == "cancelled" {
      await #expect(throws: CancellationError.self) { try await session.respond(to: "Weather") }
    } else {
      await #expect(throws: RemoteModelError.self) { try await session.respond(to: "Weather") }
    }
    #expect(usage.withLock { $0.isEmpty })
  }

  @Test("A complete tool step in an incomplete interaction never executes", arguments: [true, false])
  func incompleteInteractionTool(streaming: Bool) async throws {
    let step = #"{"type":"function_call","id":"call","name":"get_forecast","arguments":{"days":2}}"#
    let sse = """
      data: {"event_type":"step.start","index":0,"step":\(step)}

      data: {"event_type":"step.stop","index":0}

      data: {"event_type":"interaction.completed","interaction":{"status":"incomplete"}}

      """
    let reply: StubHTTPResponse =
      streaming ? .stream(chunks: [Data(sse.utf8)]) : .json(body: #"{"status":"incomplete","steps":[\#(step)]}"#)
    let transport = StubHTTPTransport([reply, try .sseFixture(named: "gemini-text-streaming.sse")])
    let counter = ForecastCallCounter()
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test"
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool(counter: counter)])
    await #expect(throws: RemoteModelError.self) { try await session.respond(to: "Weather") }
    #expect(counter.count == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("A stopped tool step neither commits a failed attempt nor carries over into its retry")
  func failedToolAttemptRetry() async throws {
    let sse = """
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call","name":"get_forecast","arguments":{"days":2}}}

      data: {"event_type":"step.stop","index":0}

      data: {"event_type":"step.start","index":1,"step":{"type":"model_output","id":"failed-step"}}

      data: {"event_type":"step.stop","index":1}

      data: {"event_type":"interaction.completed","interaction":{"status":"failed","code":503,"message":"Busy"}}

      """
    let transport = StubHTTPTransport([
      .stream(headers: HTTPHeaders(["Retry-After": "0"]), chunks: [Data(sse.utf8)]),
      .json(body: #"{"status":"completed","steps":[{"type":"model_output","text":"Recovered"}]}"#),
      try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let counter = ForecastCallCounter()
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 1))) },
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool(counter: counter)])
    let response = try await session.respond(to: "Weather")
    #expect(response.content == "Recovered")
    #expect(counter.count == 0)
    try await session.respond(to: "Next")
    try #require(transport.recordedRequests.count == 3)
    let next = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    let steps = try #require(next["input"]?.arrayValue?.filter { $0["type"] == .string("model_output") })
    #expect(steps.count == 1)
    #expect(steps.first?["content"]?[0]?["text"] == .string("Recovered"))
  }

  @Test(
    "An unsuccessful continuation releases no pending tools but still reports the first hop",
    arguments: [
      StubHTTPResponse.json(body: "{}"),
      .stream(chunks: [Data("event: interaction.completed\ndata: {}\n\n".utf8)]),
      .json(statusCode: 503, body: "{}"),
    ],
  )
  func unsuccessfulToolContinuation(_ continuation: StubHTTPResponse) async throws {
    let first =
      #"{"status":"requires_continuation","continuation_token":"more","usage":{"total_input_tokens":50,"total_output_tokens":8,"total_thought_tokens":12},"steps":[{"type":"function_call","name":"get_forecast","id":"call","arguments":{"days":2}}]}"#
    let transport = StubHTTPTransport([
      .json(body: first), continuation, try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let counter = ForecastCallCounter()
    let usage = Mutex<[RemoteTokenUsage]>([])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .disabled))
        $0.tokenUsageObserver = { value in usage.withLock { $0.append(value) } }
      },
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool(counter: counter)])
    await #expect(throws: RemoteModelError.self) { try await session.respond(to: "Weather") }
    #expect(counter.count == 0)
    #expect(usage.withLock { $0 } == [.init(inputTokens: 50, outputTokens: 20, reasoningTokens: 12)])
    #expect(transport.recordedRequests.count == 2)
  }

  @Test(
    "A pending tool permits a continuation retry, but prior text or reasoning prevents it",
    arguments: [
      nil,
      #"{"type":"model_output","text":"Partial answer"}"#,
      #"{"type":"thought","summary":[{"type":"text","text":"Checking the forecast"}]}"#,
    ],
  )
  func continuationRetryBarrier(_ outputStep: String?) async throws {
    let call = #"{"type":"function_call","name":"get_forecast","id":"call","arguments":{"days":2}}"#
    let steps = [outputStep, call].compactMap { $0 }.joined(separator: ",")
    let first = """
      {"status":"requires_continuation","continuation_token":"more","steps":[\(steps)],
       "usage":{"total_input_tokens":50,"total_output_tokens":8,"total_thought_tokens":12}}
      """
    let transport = StubHTTPTransport([
      .json(body: first),
      .json(statusCode: 503, headers: ["Retry-After": "0"], body: #"{"error":{"message":"Busy"}}"#),
      .json(body: #"{"status":"failed","code":503,"message":"Still busy","usage":{"total_input_tokens":999}}"#),
    ])
    let counter = ForecastCallCounter()
    let usage = Mutex<[RemoteTokenUsage]>([])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 1)), maxContinuations: 1)
        $0.tokenUsageObserver = { value in usage.withLock { $0.append(value) } }
      },
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool(counter: counter)])

    let error = try await #require(throws: RemoteModelError.self) { _ = try await session.respond(to: "Weather") }
    #expect(error.statusCode == 503)
    #expect(counter.count == 0)
    #expect(usage.withLock { $0 } == [.init(inputTokens: 50, outputTokens: 20, reasoningTokens: 12)])
    let tokens = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body))["continuation_token"] }
    if outputStep == nil {
      #expect(tokens == [nil, .string("more"), .string("more")])
    } else {
      #expect(tokens == [nil, .string("more")])
    }
  }

  @Test("Continuation exhaustion keeps prose and usage but discards pending tools")
  func exhaustedProseAndTool() async throws {
    let reply =
      #"{"status":"requires_continuation","continuation_token":"more","usage":{"total_input_tokens":20},"steps":[{"type":"model_output","text":"Partial text"},{"type":"function_call","name":"get_forecast","id":"call","arguments":{"days":2}}]}"#
    let transport = StubHTTPTransport([.json(body: reply)])
    let counter = ForecastCallCounter()
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: { $0.options = .init(maxContinuations: 0) },
    )
    let result = try await LanguageModelSession(model: model, tools: [ForecastTool(counter: counter)])
      .respond(to: "Weather")
    #expect(result.content == "Partial text")
    #expect(result.usage.input.totalTokenCount == 20)
    #expect(counter.count == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test(
    "Invalid Gemini tool calls report completed usage once without running the tool",
    arguments: [true, false], ["100", "3.00000000000000000000000000000000000000001"],
  )
  func invalidToolUsage(streaming: Bool, days: String) async throws {
    let step = #"{"type":"function_call","id":"call_fc_bad","name":"get_forecast","arguments":{"days":\#(days)}}"#
    let result =
      #""status":"requires_action","usage":{"total_input_tokens":20,"total_output_tokens":8,"total_thought_tokens":0}"#
    let outOfRangeToolSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_tool_oob","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":\(step)}

      event: step.stop
      data: {"event_type":"step.stop","index":0}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_tool_oob",\(result)}}

      data: [DONE]

      """
    let oobCounter = ForecastCallCounter()
    let usage = Mutex<[RemoteTokenUsage]>([])
    let response: StubHTTPResponse =
      streaming
      ? .stream(chunks: [Data(outOfRangeToolSSE.utf8)])
      : .json(body: #"{\#(result),"steps":[\#(step)]}"#)
    let oobTransport = StubHTTPTransport([response])
    let oobModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: oobTransport,
    ).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.tokenUsageObserver = { value in usage.withLock { $0.append(value) } } },
    )
    let oobSession = LanguageModelSession(model: oobModel, tools: [ForecastTool(counter: oobCounter)])
    do {
      try await oobSession.respond(to: Prompt("100 day forecast"))
      Issue.record("Expected GeneratedContent.ParsingError for out-of-range tool arguments")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains(days))
      #expect(error.debugDescription.contains("days"))
    }
    #expect(oobCounter.count == 0)
    #expect(usage.withLock { $0.map(\.inputTokens) } == [20])
    #expect(usage.withLock { $0.map(\.outputTokens) } == [8])
    #expect(oobTransport.recordedRequests.count == 1)
  }
}
