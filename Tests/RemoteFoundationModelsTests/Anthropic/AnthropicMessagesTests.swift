import Foundation
import FoundationModels
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Generable
private struct Forecast {
  @Guide(description: "Forecast days", .range(1...7))
  var days: Int
  @Guide(description: "Places", .minimumCount(1))
  var places: [String]
  var note: String?
}

private struct ForecastTool: Tool {
  let name = "forecast"
  let description = "Get a local forecast."
  var onCall: @Sendable () -> Void = {}

  func call(arguments: Forecast) async throws -> String {
    onCall()
    return (1...7).contains(arguments.days) ? "sunny" : "Use 1 to 7 days"
  }
}

private func message(_ text: String, reason: String = "end_turn") -> StubHTTPResponse {
  let body: JSONObject = [
    "type": "message", "stop_reason": .string(reason),
    "content": [["type": "text", "text": .string(text)]],
  ]
  return .json(body: body.encodedString())
}

private func stream(_ events: [String]) -> StubHTTPResponse {
  .stream(chunks: events.map { Data("data: \($0)\n\n".utf8) })
}

private let start =
  #"{"type":"message_start","message":{"usage":{"input_tokens":8,"output_tokens":1,"cache_read_input_tokens":4,"cache_creation_input_tokens":2}}}"#
private let stop = #"{"type":"message_stop"}"#

private func bodies(_ transport: StubHTTPTransport) throws -> [JSONObject] {
  try transport.recordedRequests.map { try JSONObject.parse(#require($0.body)) }
}

@Suite("Anthropic Messages")
struct AnthropicMessagesTests {
  @Test("Streams text and reports aggregate usage without double-counting partial snapshots")
  func textAndUsage() async throws {
    let transport = StubHTTPTransport([
      stream([
        start,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"Hi"}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"!"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"message_delta","usage":{"output_tokens":3,"output_tokens_details":{"thinking_tokens":2}}}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"stop_sequence"},"usage":{"output_tokens":5,"output_tokens_details":{"text_tokens":3}}}"#,
        stop,
      ])
    ])
    let usage = Mutex<[RemoteTokenUsage]>([])
    let model = AnthropicMessagesModel(
      modelID: "test", baseURL: URL(string: "https://proxy.example/api/v1/models")!,
      authentication: .apiKeyProvider { "key" },
      options: .init(promptCaching: .systemPrefix(ttl: .oneHour)), transport: transport,
      extraHeaders: ["Anthropic-Version": "stale", "X-Api-Key": "duplicate"],
      outboundRequestObserver: { snapshot in #expect(HTTPHeaders(snapshot.headers)["x-api-key"] == nil) },
      tokenUsageObserver: { value in usage.withLock { $0.append(value) } },
    )
    let session = LanguageModelSession(model: model, instructions: "Be brief.")
    let result = try await session.respond(to: "Hi", options: .init(temperature: 0.2, maximumResponseTokens: 77))
    #expect(result.content == "Hi!")
    #expect(result.usage.input.totalTokenCount == 14)
    #expect(result.usage.output.totalTokenCount == 5)
    #expect(
      usage.withLock { $0 } == [
        RemoteTokenUsage(inputTokens: 14, outputTokens: 5, cachedInputTokens: 4, reasoningTokens: 2)
      ])
    let request = try #require(transport.recordedRequests.first)
    #expect(request.url.absoluteString == "https://proxy.example/api/v1/messages")
    #expect(HTTPHeaders(request.headers).allValues(for: "x-api-key") == ["key"])
    #expect(HTTPHeaders(request.headers).allValues(for: "anthropic-version") == ["2026-10-21"])
    let body = try #require(bodies(transport).first)
    #expect(body["system"]?[0]?["cache_control"]?["ttl"] == "1h")
    #expect(body["cache_control"] == nil && body["temperature"] == nil && body["max_tokens"] == 77)
  }

  @Test("Multiple text blocks form one answer but retain their replay order", arguments: ["end_turn", "max_tokens"])
  func multipleTextBlocks(reason: String) async throws {
    let blocks: [JSONValue] = [
      ["type": "text", "text": "First "],
      ["type": "thinking", "thinking": "", "signature": "sig"],
      ["type": "text", "text": "second"],
    ]
    let json = StubHTTPResponse.json(
      body: #"{"content":\#(JSONValue.array(blocks).encodedString()),"stop_reason":"\#(reason)"}"#)
    let sse = blockStream(blocks, reason: reason)
    for first in [json, sse] {
      let transport = StubHTTPTransport([first, message("ok")])
      let model = AnthropicMessagesModel(
        modelID: "test", authentication: .none, options: .init(replaysPriorTurnReasoning: true), transport: transport,
      )
      let session = LanguageModelSession(model: model)
      let reply = try await session.respond(to: "one")
      #expect(reply.content == "First second")
      _ = try await session.respond(to: "two")
      let history = try #require(bodies(transport).last?["messages"]?[1]?["content"]?.arrayValue)
      #expect(history == blocks)
    }
  }

  private func blockStream(_ blocks: [JSONValue], reason: String) -> StubHTTPResponse {
    var events = [start]
    for (index, block) in blocks.enumerated() {
      events.append(#"{"type":"content_block_start","index":\#(index),"content_block":\#(block.encodedString())}"#)
      events.append(#"{"type":"content_block_stop","index":\#(index)}"#)
    }
    return stream(events + [#"{"type":"message_delta","delta":{"stop_reason":"\#(reason)"}}"#, stop])
  }

  @Test("Overlapping text deltas are delivered and validated in the same block order", arguments: [true, false])
  func interleavedText(firstStopsFirst: Bool) async throws {
    let transport = StubHTTPTransport([
      stream([
        start,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"{\"days\":"}}"#,
        #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":",\"places\":"}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"3"}}"#,
        firstStopsFirst ? #"{"type":"content_block_stop","index":0}"# : #"{"type":"ping"}"#,
        #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"[\"Tokyo\"]}"}}"#,
        #"{"type":"content_block_stop","index":1}"#,
        firstStopsFirst ? #"{"type":"ping"}"# : #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#, stop,
      ])
    ])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    let result = try await LanguageModelSession(model: model).respond(to: "Forecast?", generating: Forecast.self)
    #expect(result.content.days == 3 && result.content.places == ["Tokyo"])
  }

  @Test("Preserves empty signed and redacted blocks, lets the tool correct valid but out-of-range arguments")
  func toolsAndReplay() async throws {
    let transport = StubHTTPTransport([
      stream([
        start,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"opaque"}}"#,
        #"{"type":"content_block_stop","index":1}"#,
        #"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"f","name":"forecast","input":{}}}"#,
        #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"days\":9,"}}"#,
        #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"places\":[\"Kyoto\"]}"}}"#,
        #"{"type":"content_block_stop","index":2}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":10}}"#, stop,
      ]),
      .json(
        body:
          #"{"content":[{"type":"tool_use","id":"g","name":"forecast","input":{"days":3,"places":["Kyoto"]}}],"stop_reason":"tool_use"}"#
      ),
      message("sunny"), message("done"), message("other"),
    ])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    let session = LanguageModelSession(model: model, tools: [ForecastTool()])
    let reply = try await session.respond(to: "Forecast?")
    #expect(reply.content == "sunny")
    #expect(session.usage.input.totalTokenCount == 14)
    let other = AnthropicMessagesModel(
      modelID: "other", authentication: .none,
      options: .init(replaysPriorTurnReasoning: true), transport: transport,
    )
    let foreign = LanguageModelSession(model: other, transcript: session.transcript)
    _ = try await session.respond(to: "next")
    _ = try await foreign.respond(to: "elsewhere")
    let requests = try bodies(transport)
    try #require(requests.count == 5)
    let blocks = try #require(requests[1]["messages"]?[1]?["content"]?.arrayValue)
    try #require(blocks.count == 3)
    #expect(blocks[0] == ["type": "thinking", "thinking": "", "signature": "sig"])
    #expect(blocks[1] == ["type": "redacted_thinking", "data": "opaque"])
    #expect(blocks[2]["input"]?["days"] == 9)
    #expect(requests[1]["messages"]?[2]?["content"]?[0]?["tool_use_id"] == "f")
    #expect(requests[1].encodedString().contains("Use 1 to 7 days"))
    #expect(requests[2].encodedString().contains("sunny"))
    for request in requests.suffix(2) {
      #expect(!request.encodedString().contains("opaque"))
      #expect(!request.encodedString().contains("signature"))
    }
  }

  @Test("Guided tool turns replay interleaved text without parsing it as the final answer", arguments: [true, false])
  func guidedToolReplay(streaming: Bool) async throws {
    let blocks: [JSONValue] = [
      ["type": "thinking", "thinking": "", "signature": "sig"],
      ["type": "text", "text": "Checking the forecast."],
      ["type": "tool_use", "id": "f", "name": "forecast", "input": ["days": 3, "places": ["Kyoto"]]],
      ["type": "text", "text": "Checking another place."],
      ["type": "tool_use", "id": "g", "name": "forecast", "input": ["days": 5, "places": ["Tokyo"]]],
    ]
    let first: StubHTTPResponse
    if streaming {
      first = blockStream(blocks, reason: "tool_use")
    } else {
      first = .json(body: #"{"content":\#(JSONValue.array(blocks).encodedString()),"stop_reason":"tool_use"}"#)
    }
    let transport = StubHTTPTransport([first, message(#"{"days":3,"places":["Kyoto"]}"#), message("next")])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    let session = LanguageModelSession(model: model, tools: [ForecastTool()], instructions: "Use tools.")
    let reply = try await session.respond(to: "Forecast?", generating: Forecast.self)
    #expect(reply.content.days == 3)
    let requests = try bodies(transport)
    try #require(requests.count == 2)
    let replay = try #require(requests[1]["messages"]?[1]?["content"]?.arrayValue)
    try #require(replay.count == blocks.count)
    for (actual, expected) in zip(replay, blocks) {
      if expected["type"] == "tool_use" {
        // GeneratedContent can reorder object keys, but not blocks or argument values.
        #expect(actual["type"] == "tool_use")
        #expect(actual["id"] == expected["id"])
        #expect(actual["name"] == expected["name"])
        #expect(actual["input"]?["days"] == expected["input"]?["days"])
        #expect(actual["input"]?["places"] == expected["input"]?["places"])
      } else {
        #expect(actual == expected)
      }
    }
    let results = try #require(requests[1]["messages"]?[2]?["content"]?.arrayValue)
    #expect(Set(results.compactMap { $0["tool_use_id"]?.stringValue }) == ["f", "g"])

    let partialHistory = Transcript(
      entries: session.transcript.filter { entry in
        if case .toolOutput(let result) = entry { return result.id != "f" }
        return true
      })
    _ = try await LanguageModelSession(model: model, transcript: partialHistory).respond(to: "Continue")
    let retained = try #require(bodies(transport).last?["messages"]?[1]?["content"]?.arrayValue)
    #expect(retained.compactMap { $0["id"]?.stringValue } == ["g"])
    #expect(retained.compactMap { $0["text"]?.stringValue } == ["Checking the forecast.", "Checking another place."])
  }

  @Test("Missing block indices must not execute even one tool")
  func incompleteBatch() async throws {
    let calls = Mutex(0)
    let tool = ForecastTool(onCall: { calls.withLock { $0 += 1 } })
    let transport = StubHTTPTransport([
      stream([
        start,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"f","name":"forecast","input":{"days":3,"places":["Kyoto"]}}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"g","name":"forecast","input":{"days":2,"places":["Tokyo"]}}}"#,
        #"{"type":"content_block_stop","index":2}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#, stop,
      ]),
      message("unexpected"),
    ])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    do {
      _ = try await LanguageModelSession(model: model, tools: [tool]).respond(to: "Forecast?")
      Issue.record("Accepted an incomplete tool batch")
    } catch RemoteModelError.streamInterrupted {}
    #expect(calls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Rejects disabled or unknown tools before dispatching any member of the batch", arguments: [true, false])
  func enabledToolsOnly(disallowed: Bool) async throws {
    let calls = Mutex(0)
    let tool = ForecastTool(onCall: { calls.withLock { $0 += 1 } })
    var blocks: [JSONValue] = [
      ["type": "tool_use", "id": "f", "name": "forecast", "input": ["days": 2, "places": ["Tokyo"]]]
    ]
    if !disallowed {
      blocks.append(["type": "tool_use", "id": "g", "name": "other", "input": [:]])
    }
    let transport = StubHTTPTransport([blockStream(blocks, reason: "tool_use"), message("unexpected")])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    let session = LanguageModelSession(model: model, tools: [tool])
    var options = GenerationOptions()
    options.toolCallingMode = disallowed ? .disallowed : .allowed
    do {
      _ = try await session.respond(to: "Forecast?", options: options)
      Issue.record("Accepted a call outside the advertised tools")
    } catch RemoteModelError.incompatibleEndpoint {}
    #expect(calls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("An empty follow-up cannot leave an assistant message as the last turn", arguments: ["", " \n "])
  func emptyPrompt(text: String) async throws {
    let transport = StubHTTPTransport([message("first"), message("unexpected")])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    let session = LanguageModelSession(model: model)
    _ = try await session.respond(to: "hi")
    do {
      _ = try await session.respond(to: Prompt(text))
      Issue.record("Sent an empty user prompt")
    } catch LanguageModelError.unsupportedTranscriptContent {}
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Imported results precede user blocks and standalone whitespace never reaches Messages")
  func importedToolResults() async throws {
    let calls = try ["a", "b"].map { id in
      Transcript.ToolCall(id: id, toolName: "forecast", arguments: try GeneratedContent(json: "{}"))
    }
    let transcript = Transcript(entries: [
      .prompt(
        .init(segments: [.text(.init(content: "one")), .text(.init(content: "\n")), .text(.init(content: "two"))])),
      .response(.init(segments: [.text(.init(content: " \t"))])),
      .toolCalls(.init(calls)),
      .prompt(.init(segments: [.text(.init(content: "then"))])),
      .toolOutput(.init(id: "b", toolName: "forecast", segments: [.text(.init(content: "ok"))])),
      .toolOutput(.init(id: "a", toolName: "forecast", segments: [.text(.init(content: "ok"))])),
    ])
    let transport = StubHTTPTransport([message("ok")])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    _ = try await LanguageModelSession(model: model, transcript: transcript).respond(to: "now")
    let messages = try #require(bodies(transport).first?["messages"]?.arrayValue)
    try #require(messages.count == 3)
    #expect(messages[0]["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined() == "one\ntwo")
    for message in messages {
      for part in message["content"]?.arrayValue ?? [] where part["type"] == "text" {
        #expect(part["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
      }
    }
    let content = try #require(messages[2]["content"]?.arrayValue)
    #expect(content.compactMap { $0["type"]?.stringValue } == ["tool_result", "tool_result", "text", "text"])
    #expect(content.compactMap { $0["tool_use_id"]?.stringValue } == ["b", "a"])
    #expect(content.compactMap { $0["text"]?.stringValue } == ["then", "now"])
  }

  @Test("Removing a whole tool result batch preserves the order of different assistant messages")
  func prunedBatchOrder() async throws {
    let first = blockStream(
      [
        ["type": "thinking", "thinking": "", "signature": "sig"],
        ["type": "text", "text": "Checking."],
        ["type": "tool_use", "id": "f", "name": "forecast", "input": ["days": 2, "places": ["Tokyo"]]],
      ], reason: "tool_use",
    )
    let transport = StubHTTPTransport([first, message("Sunny."), message("done")])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    let session = LanguageModelSession(model: model, tools: [ForecastTool()])
    _ = try await session.respond(to: "Forecast?")
    let history = Transcript(
      entries: session.transcript.filter {
        if case .toolOutput = $0 { return false }
        return true
      })
    _ = try await LanguageModelSession(model: model, transcript: history).respond(to: "Continue")
    let replay = try #require(bodies(transport).last?["messages"]?[1]?["content"]?.arrayValue)
    #expect(replay.compactMap { $0["text"]?.stringValue } == ["Checking.", "Sunny."])
    #expect(replay.allSatisfy { $0["type"] == "text" })
  }

  @Test("Reports usage before rejecting a final @Guide violation and merges effort with output schema")
  func structuredValidation() async throws {
    let transport = StubHTTPTransport([
      stream([
        start,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"{\"days\":9,\"places\":[\"Kyoto\"]}"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":8}}"#, stop,
      ])
    ])
    let usage = Mutex<[RemoteTokenUsage]>([])
    let model = AnthropicMessagesModel(
      modelID: "test", authentication: .none, transport: transport,
      tokenUsageObserver: { value in usage.withLock { $0.append(value) } },
    )
    let session = LanguageModelSession(model: model)
    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await session.respond(
        to: "forecast", generating: Forecast.self, contextOptions: .init(reasoningLevel: .deep),
      )
    }
    #expect(usage.withLock { $0.map(\.outputTokens) } == [8])
    let request = try #require(bodies(transport).first)
    #expect(request["max_tokens"] == 4096 && request["thinking"] == nil && request["cache_control"] == nil)
    #expect(request["output_config"]?["effort"] == "high")
    let days = try #require(request["output_config"]?["format"]?["schema"]?["properties"]?["days"])
    #expect(days["maximum"] == nil && days["description"]?.stringValue?.contains("Maximum value: 7") == true)
  }

  @Test("Explicit tool strict rejection and schema fallback compose in either order", arguments: [true, false])
  func compatibility(strictFirst: Bool) async throws {
    let strictError =
      strictFirst ? "tools.0.custom.strict: Extra inputs are not permitted" : "tools[0].strict is not supported"
    let strict = StubHTTPResponse.json(
      statusCode: 400, body: #"{"error":{"message":"\#(strictError)"}}"#,
    )
    let portable = StubHTTPResponse.json(
      statusCode: 400, body: #"{"error":{"message":"tools[0].input_schema: minItems is not allowed"}}"#,
    )
    let transport = StubHTTPTransport([
      strictFirst ? strict : portable, strictFirst ? portable : strict,
      message(#"{"days":3,"places":["Kyoto"]}"#),
    ])
    let model = AnthropicMessagesModel(
      modelID: "test", authentication: .none,
      options: .init(
        apiVersion: .v20230601, thinking: .adaptive(display: .summarized), promptCaching: .automatic(),
        compatibilityPolicy: .adaptive,
      ), transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool()])
    _ = try await session.respond(to: "forecast", generating: Forecast.self, options: .init(temperature: 0.3))
    let requests = try bodies(transport)
    try #require(requests.count == 3)
    for (index, body) in requests.enumerated() {
      let tool = try #require(body["tools"]?[0])
      let hasStrict = index == 0 || (index == 1 && !strictFirst)
      let hasCount = index == 0 || (index == 1 && strictFirst)
      #expect(tool["strict"] == (hasStrict ? .bool(true) : nil))
      for schema in [tool["input_schema"], body["output_config"]?["format"]?["schema"]] {
        #expect(schema?["required"] == ["days", "places"])
        #expect(schema?["properties"]?["note"]?["type"] == "string")
      }
      #expect((tool["input_schema"]?["properties"]?["places"]?["minItems"] == 1) == hasCount)
      #expect((body["output_config"]?["format"]?["schema"]?["properties"]?["places"]?["minItems"] == 1) == hasCount)
      #expect(body["thinking"]?["display"] == "summarized" && body["cache_control"]?["ttl"] == "5m")
      #expect(body["temperature"] == 0.3)
    }
  }

  @Test(
    "Mentioning strict in a keyword rejection does not disable it", arguments: [CompatibilityPolicy.strict, .adaptive],
  )
  func constraintRejectionMentionsStrict(policy: CompatibilityPolicy) async throws {
    let transport = StubHTTPTransport([
      .json(
        statusCode: 400,
        body: #"{"error":{"message":"tools[0].input_schema: minItems is not supported when tools[0].strict is true"}}"#,
      ),
      message("ok"), message("next"),
    ])
    let model = AnthropicMessagesModel(
      modelID: "test", authentication: .none, options: .init(compatibilityPolicy: policy), transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool()])
    _ = try await session.respond(to: "one")
    _ = try await session.respond(to: "two")
    let requests = try bodies(transport)
    #expect(requests.map { $0["tools"]?[0]?["strict"] } == [true, true, true])
    #expect(requests.map { $0["tools"]?[0]?["input_schema"]?["properties"]?["places"]?["minItems"] } == [1, nil, 1])
  }

  @Test("Shared strict capability retries both in-flight requests but notifies only once")
  func sharedLatch() async throws {
    let a = StubHTTPStreamController()
    let b = StubHTTPStreamController()
    let transport = StubHTTPTransport([
      .controlledStream(statusCode: 400, controller: a), .controlledStream(statusCode: 400, controller: b),
      message("ok"), message("ok"), message("ok"),
    ])
    let events = Mutex<[CompatibilityEvent]>([])
    let model = AnthropicMessagesModel(
      modelID: "test", authentication: .none, options: .init(compatibilityPolicy: .adaptive),
      transport: transport, compatibilityEventObserver: { event in events.withLock { $0.append(event) } },
    )
    @Sendable func run() async throws {
      _ = try await LanguageModelSession(model: model, tools: [ForecastTool()]).respond(to: "forecast")
    }
    async let first: Void = run()
    async let second: Void = run()
    try await a.waitUntilAttached()
    try await b.waitUntilAttached()
    for controller in [a, b] {
      controller.yield(#"{"error":{"message":"tools.0.strict: Extra inputs are not permitted"}}"#)
      controller.finish()
    }
    _ = try await (first, second)
    try await run()
    #expect(events.withLock { $0.count } == 1)
    let requests = try bodies(transport)
    #expect(requests.map { $0["tools"]?[0]?["strict"] } == [true, true, nil, nil, nil])
  }

  @Test("Does not weaken requests for unrelated 400s, unsupported formats, or strict mode")
  func strictFailures() async throws {
    for error in [
      "tools[0].strict is not supported", "output_config.format is not supported", "max_tokens is invalid",
      "output_config.effort is not supported with a strict schema",
      "Unknown keyword: output_config.effort",
      "output_config.format: JSON schema format is not supported by this model",
      "max_tokens: 8192 is not valid. The maximum for structured output is 4096.",
    ] {
      let transport = StubHTTPTransport([.json(statusCode: 400, body: #"{"error":{"message":"\#(error)"}}"#)])
      let model = AnthropicMessagesModel(
        modelID: "test", authentication: .none, options: .init(retryPolicy: .disabled), transport: transport,
      )
      let session = LanguageModelSession(model: model, tools: [ForecastTool()])
      await #expect(throws: RemoteModelError.self) {
        _ = try await session.respond(
          to: "forecast", generating: Forecast.self, contextOptions: .init(reasoningLevel: .moderate),
        )
      }
      #expect(transport.recordedRequests.count == 1)
    }
  }

  @Test("Explicit tool strict rejection with a format condition keeps the output format")
  func strictRejectionMentionsFormat() async throws {
    let transport = StubHTTPTransport([
      .json(
        statusCode: 400,
        body: #"{"error":{"message":"tools[0].strict is not supported when output_config.format is present"}}"#,
      ),
      message(#"{"days":3,"places":["Kyoto"]}"#), message("ok"),
    ])
    let model = AnthropicMessagesModel(
      modelID: "test", authentication: .none, options: .init(compatibilityPolicy: .adaptive), transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [ForecastTool()])
    _ = try await session.respond(to: "forecast", generating: Forecast.self)
    _ = try await session.respond(to: "now in plain text")
    let requests = try bodies(transport)
    try #require(requests.count == 3)
    #expect(requests[1]["tools"]?[0]?["strict"] == nil)
    #expect(requests[1]["output_config"]?["format"] == requests[0]["output_config"]?["format"])
    #expect(requests[2]["tools"]?[0]?["strict"] == true)
  }

  @Test("Named, nested and type-only errors use the same retry classification across JSON and SSE")
  func gatewayErrors() async throws {
    let typeOnly = #"{"type":"overloaded_error"}"#
    let nested = #"{"error":{"type":"overloaded_error"}}"#
    let errors: [StubHTTPResponse] = [
      .stream(chunks: [Data("event: error\ndata: \(typeOnly)\n\n".utf8)]),
      .stream(chunks: [Data("event: overloaded_error\ndata: {}\n\n".utf8)]),
      stream([nested]), stream([typeOnly]), .json(body: typeOnly), .json(body: nested),
    ]
    for error in errors {
      try await retryOverload(error)
    }
  }

  @Test("Embedded rate limits honor the HTTP response's Retry-After even on HTTP 200")
  func embeddedBackoff() async throws {
    let error = #"{"error":{"type":"rate_limit_error"}}"#
    let responses: [StubHTTPResponse] = [
      .json(headers: ["Retry-After": "120"], body: error),
      .stream(
        headers: HTTPHeaders(["Retry-After": "120", "Content-Type": "text/event-stream"]),
        chunks: [Data("event: error\ndata: \(error)\n\n".utf8)],
      ),
    ]
    for first in responses {
      let transport = StubHTTPTransport([first, message("unexpected retry")])
      let model = AnthropicMessagesModel(
        modelID: "test", authentication: .none, options: .init(retryPolicy: .init(initialDelay: .zero)),
        transport: transport,
      )
      do {
        _ = try await LanguageModelSession(model: model).respond(to: "test")
        Issue.record("Server wait exceeds the configured cap")
      } catch LanguageModelError.rateLimited(let details) {
        #expect(details.resetDate != nil)
      }
      #expect(transport.recordedRequests.count == 1)
    }
  }

  private func retryOverload(_ error: StubHTTPResponse) async throws {
    let transport = StubHTTPTransport([
      error,
      .json(
        body: #"{"error":null,"content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn"}"#
      ),
    ])
    let model = AnthropicMessagesModel(
      modelID: "test", authentication: .none, options: .init(retryPolicy: .init(initialDelay: .zero)),
      transport: transport,
    )
    let reply = try await LanguageModelSession(model: model).respond(to: "Hi")
    #expect(reply.content == "ok")
    #expect(transport.recordedRequests.count == 2)
  }

  @Test("String errors in a successful JSON or SSE response still report context overflow")
  func stringErrors() async throws {
    let error = #"{"error":"prompt is too long: 120 tokens > 100 maximum"}"#
    for response in [StubHTTPResponse.json(body: error), stream([error])] {
      let model = AnthropicMessagesModel(
        modelID: "test", authentication: .none, transport: StubHTTPTransport([response]),
      )
      do {
        _ = try await LanguageModelSession(model: model).respond(to: "test")
        Issue.record("Expected a context error")
      } catch LanguageModelError.contextSizeExceeded(let info) {
        #expect(info.contextSize == 100 && info.tokenCount == 120)
      }
    }
  }

  @Test("Only pre-commit stream overloads can retry; premature EOF never succeeds")
  func streamFailures() async throws {
    let error = #"{"type":"error","error":{"type":"overloaded_error"}}"#
    let text = #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"partial"}}"#
    let transport = StubHTTPTransport([
      stream([start, error]), message("ok"), stream([start, text, error]), stream([start]),
    ])
    let model = AnthropicMessagesModel(
      modelID: "test", authentication: .none,
      options: .init(retryPolicy: .init(initialDelay: .zero)), transport: transport,
    )
    let response = try await LanguageModelSession(model: model).respond(to: "one")
    #expect(response.content == "ok")
    for count in [3, 4] {
      await #expect(throws: RemoteModelError.self) {
        _ = try await LanguageModelSession(model: model).respond(to: "again")
      }
      #expect(transport.recordedRequests.count == count)
    }
  }

  @Test("Stop reasons distinguish truncation, refusal, context overflow and unsupported server tools")
  func terminalReasons() async throws {
    let transport = StubHTTPTransport([
      message("part", reason: "max_tokens"), message("{}", reason: "max_tokens"),
      message("no", reason: "refusal"), message("", reason: "model_context_window_exceeded"),
      message("", reason: "pause_turn"), message("", reason: "tool_use"), message("", reason: "unknown"),
      .json(
        body: #"{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"1","name":"forecast","input":[]} ]}"#),
    ])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    func session() -> LanguageModelSession { LanguageModelSession(model: model, tools: [ForecastTool()]) }
    let partial = try await session().respond(to: "one")
    #expect(partial.content == "part")
    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await session().respond(to: "two", generating: Forecast.self)
    }
    do {
      _ = try await session().respond(to: "three")
      Issue.record("Expected refusal")
    } catch LanguageModelError.refusal {}
    do {
      _ = try await session().respond(to: "four")
      Issue.record("Expected context overflow")
    } catch LanguageModelError.contextSizeExceeded {}
    for _ in 0..<4 {
      await #expect(throws: RemoteModelError.self) { _ = try await session().respond(to: "invalid") }
    }
    #expect(transport.recordedRequests.count == 8)
  }

  @Test("Cancelling a Messages request closes the active stream and never retries")
  func cancellation() async throws {
    let controller = StubHTTPStreamController()
    let transport = StubHTTPTransport([.controlledStream(controller: controller)])
    let model = AnthropicMessagesModel(modelID: "test", authentication: .none, transport: transport)
    let task = Task { try await LanguageModelSession(model: model).respond(to: "hello").content }
    try await controller.waitUntilAttached()
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    try await controller.waitUntilCancelled()
    #expect(transport.recordedRequests.count == 1)
  }
}
