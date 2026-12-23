import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Generable
private struct EnvelopeEntry {
  var value: String
  @Guide(description: "Quantity", .range(1...5))
  var count: Int
}

@Generable
private struct Flag {
  var value: Bool
}

// Channel events are opaque. Render each captured event in isolation so a later correction
// cannot hide an incorrect append, without depending on the framework's snapshot timing.
private struct FragmentModel: LanguageModel {
  let event: LanguageModelExecutorGenerationChannel.Event
  let capabilities = LanguageModelCapabilities([])
  let executorConfiguration = Executor.Configuration()

  struct Executor: LanguageModelExecutor {
    struct Configuration: Hashable, Sendable {}
    let configuration: Configuration

    nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest, model: FragmentModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      await channel.send(model.event)
    }
  }
}

@Suite("OpenAI Structured Output Envelopes")
struct OpenAIStructuredOutputEnvelopeTests {
  private func session(
    chat: Bool, transport: StubHTTPTransport, output: OpenAIStructuredOutput = .default,
    observer: TokenUsageObserver? = nil,
  ) -> LanguageModelSession {
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    if chat {
      let model = OpenAIChatCompletionsModel(
        id: "test", endpoint: endpoint, options: .init(structuredOutput: output), tokenUsageObserver: observer,
      )
      return LanguageModelSession(model: model)
    }
    let model = OpenAIResponsesModel(
      id: "test", endpoint: endpoint, options: .init(structuredOutput: output), tokenUsageObserver: observer,
    )
    return LanguageModelSession(model: model)
  }

  private func reply(_ text: String, chat: Bool) throws -> StubHTTPResponse {
    let quoted = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
    return .json(
      body: chat
        ? #"{"choices":[{"message":{"content":\#(quoted)},"finish_reason":"stop"}]}"#
        : #"{"status":"completed","output_text":\#(quoted)}"#)
  }

  private func delta(_ text: String, chat: Bool, phased: Bool = true) throws -> String {
    let quoted = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
    let phase = phased ? #""phase":"final_answer","# : ""
    let payload =
      chat
      ? #"{"choices":[{"delta":{"content":\#(quoted)}}]}"#
      : #"{"type":"response.output_text.delta","output_index":0,\#(phase)"delta":\#(quoted)}"#
    return "data: \(payload)\n\n"
  }

  private func completion(chat: Bool) -> String {
    chat ? "data: [DONE]\n\n" : "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"
  }

  @Test("A strict scalar travels in a closed object but returns as a Double", arguments: [true, false])
  func scalar(chat: Bool) async throws {
    let transport = StubHTTPTransport([try reply(#"{"value":42}"#, chat: chat)])
    let session = session(chat: chat, transport: transport)
    let result = try await session.respond(to: "What is 6 times 7?", generating: Double.self)
    #expect(result.content == 42)

    let request = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
    let format = try #require(chat ? request["response_format"]?["json_schema"] : request["text"]?["format"])
    #expect(format["strict"] == .bool(true))
    #expect(
      format["schema"]
        == .object([
          "type": .string("object"),
          "properties": .object(["value": .object(["type": .string("number")])]),
          "required": .array([.string("value")]),
          "additionalProperties": .bool(false),
        ]))
  }

  @Test("The requested type distinguishes a Boolean from a caller's value object", arguments: [true, false])
  func callerDefinedValue(chat: Bool) async throws {
    let answer = try reply(#"{"value":false}"#, chat: chat)
    let transport = StubHTTPTransport([answer, answer])
    let session = session(chat: chat, transport: transport)
    let flag = try await session.respond(to: "False", generating: Bool.self)
    let object = try await session.respond(to: "False in an object", generating: Flag.self)
    #expect(!flag.content)
    #expect(!object.content.value)
    let request = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let schema = chat ? request["response_format"]?["json_schema"]?["schema"] : request["text"]?["format"]?["schema"]
    #expect(schema?["properties"]?["value"]?["type"] == .string("boolean"))
  }

  @Test(
    "Opting out keeps the direct root without turning off strictness",
    arguments: [true, false], [true, false],
  )
  func bareArray(chat: Bool, strict: Bool) async throws {
    let transport = StubHTTPTransport([try reply(#"["red","blue"]"#, chat: chat)])
    let format: OpenAIStructuredOutput =
      strict
      ? .jsonSchema(wrapsNonObjectRoots: false) : .jsonSchema(.init(strict: false))
    let result = try await session(chat: chat, transport: transport, output: format)
      .respond(to: "List two colors", generating: [String].self)
    #expect(result.content == ["red", "blue"])
    let request = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
    let settings = try #require(chat ? request["response_format"]?["json_schema"] : request["text"]?["format"])
    #expect(settings["strict"] == .bool(strict))
    #expect(settings["schema"]?["type"] == .string("array"))
    #expect(settings["schema"]?["items"]?["type"] == .string("string"))
  }

  @Test("Only inner text crosses the pre-commit retry barrier", arguments: [true, false], [true, false])
  func retryBarrier(chat: Bool, sentDigit: Bool) async throws {
    var events = try delta(#"{"value":"#, chat: chat)
    if sentDigit { events += try delta("4", chat: chat) }
    events += "event: error\ndata: {\"type\":\"error\",\"error\":{\"code\":503,\"message\":\"Busy\"}}\n\n"
    let transport = StubHTTPTransport([
      .stream(headers: HTTPHeaders(["Retry-After": "0"]), chunks: [Data(events.utf8)]),
      try reply(#"{"value":42}"#, chat: chat),
    ])
    let session = session(chat: chat, transport: transport)
    do {
      let result = try await session.respond(to: "Number", generating: Double.self)
      #expect(!sentDigit)
      #expect(result.content == 42)
    } catch let error as RemoteModelError {
      #expect(sentDigit)
      #expect(error.statusCode == 503)
    }
    #expect(transport.recordedRequests.count == (sentDigit ? 1 : 2))
  }

  @Test("An array suffix behind an empty unphased message cannot block a pre-commit retry")
  func emptyPlaceholderRetry() async throws {
    let events = #"""
      data: {"type":"response.output_item.added","output_index":0,"item":{"id":"a","type":"message","content":[]}}

      data: {"type":"response.output_text.delta","output_index":1,"phase":"final_answer","delta":"{\"value\":true}]}"}

      data: {"type":"response.failed","response":{"status":"failed","error":{"code":503,"message":"Busy"}}}

      """#
    let transport = StubHTTPTransport([
      .stream(headers: HTTPHeaders(["Retry-After": "0"]), chunks: [Data(events.utf8)]),
      try reply(#"{"value":[{"value":false}]}"#, chat: false),
    ])
    let answer = try await session(chat: false, transport: transport).respond(to: "Flags", generating: [Flag].self)
    #expect(answer.content.map(\.value) == [false])
    #expect(transport.recordedRequests.count == 2)
  }

  @Test(
    "A strict envelope has exactly one value and no trailing data",
    arguments: [true, false],
    [
      "42", "{}", #"{"other":42}"#, #"{"value":42,"value":42}"#, #"{"value":42,"extra":0}"#,
      #"{"value":42}{}"#, #"{"value":42,"#, #"{"value":null}"#, #"{"value":"42"}"#,
    ],
  )
  func invalidEnvelope(chat: Bool, text: String) async throws {
    let transport = StubHTTPTransport([try reply(text, chat: chat)])
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await session(chat: chat, transport: transport).respond(to: "Number", generating: Double.self)
    }
  }

  @Test("An envelope prefix is not an answer and cannot mask a refusal", arguments: [true, false])
  func refusedAfterPrefix(chat: Bool) async throws {
    let explanation = "Declined https://example.test/notice?page=2#fees"
    let refusal =
      chat
      ? #"{"choices":[{"delta":{"refusal":"\#(explanation)"},"finish_reason":"stop"}]}"#
      : #"{"type":"response.refusal.delta","output_index":0,"delta":"\#(explanation)"}"#
    let events = try delta(#"{"value":"#, chat: chat) + "data: \(refusal)\n\n" + completion(chat: chat)
    let transport = StubHTTPTransport([.stream(chunks: [Data(events.utf8)])])
    do {
      try await session(chat: chat, transport: transport).respond(to: "Number", generating: Double.self)
      Issue.record("Expected a refusal")
    } catch LanguageModelError.refusal(let details) {
      #expect(try await details.explanation.content == explanation)
      #expect(!details.debugDescription.contains("Declined"))
      #expect(!details.debugDescription.contains("example.test"))
    }
  }

  @Test("An incomplete response does not copy the provider's reason into the parsing diagnostic")
  func incompleteDiagnostic() async throws {
    let body = #"{"status":"incomplete","incomplete_details":{"reason":"order-471"},"output_text":"{\"value\":4"}"#
    let transport = StubHTTPTransport([.json(body: body)])
    do {
      try await session(chat: false, transport: transport).respond(to: "Number", generating: Double.self)
      Issue.record("Expected an incomplete response")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains("4"))
      #expect(!error.debugDescription.contains("order-471"))
    }
  }

  @Test("A late extra field stops answer delivery but preserves terminal usage", arguments: [true, false])
  func lateFailure(chat: Bool) async throws {
    let fragments = try [#"{"value":4"#, #"2,"extra":"#, "99}"].map { try delta($0, chat: chat) }.joined()
    let terminal =
      chat
      ? #"{"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"completion_tokens":17}}"#
      : #"{"type":"response.completed","response":{"status":"completed","usage":{"output_tokens":17}}}"#
    let transport = StubHTTPTransport([.stream(chunks: [Data((fragments + "data: \(terminal)\n\n").utf8)])])
    let usage = Mutex<[Int]>([])
    let session = session(chat: chat, transport: transport) { value in
      usage.withLock { $0.append(value.outputTokens) }
    }
    let stream = session.streamResponse(to: "Number", generating: Double.self)
    do {
      for try await partial in stream {
        #expect(!partial.rawContent.jsonString.contains("extra"))
      }
      _ = try await stream.collect()
      Issue.record("An invalid envelope must not succeed with a partial value")
    } catch is GeneratedContent.ParsingError {
      #expect(usage.withLock { $0 } == [17])
    }
  }

  @Test("Description hints still validate the inner array against the original guide", arguments: [true, false])
  func invalidInnerValue(chat: Bool) async throws {
    let array = #"[{"value":"tea","count":6}]"#
    let transport = StubHTTPTransport([try reply(#"{"value":\#(array)}"#, chat: chat)])
    let session = session(
      chat: chat, transport: transport, output: .jsonSchema(.init(constraintEncoding: .descriptionHints)),
    )
    do {
      try await session.respond(to: "Entries", generating: [EnvelopeEntry].self)
      Issue.record("Expected count outside the original guide to fail")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent == array)
      #expect(error.debugDescription.contains("$[0].count"))
    }
  }

  @Test(
    "Confirmed scalar fragments reach the generation channel in order before completion",
    arguments: ["chat", "responses", "late-phase", "held-prefix", "empty-prefix"],
  )
  func incrementalScalar(_ dialect: String) async throws {
    let chat = dialect == "chat"
    let emptyPrefix = dialect == "empty-prefix"
    let heldPrefix = dialect == "held-prefix" || emptyPrefix
    let phased = dialect != "late-phase" && !heldPrefix
    let controller = StubHTTPStreamController()
    if emptyPrefix {
      controller.yield(
        #"data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","content":[]}}"#
          + "\n\n")
    } else {
      controller.yield(try delta(#"{"value":"#, chat: chat, phased: phased))
      controller.yield(try delta("4", chat: chat, phased: phased))
    }
    if heldPrefix {
      controller.yield(
        #"data: {"type":"response.output_text.delta","output_index":1,"phase":"final_answer","delta":"2}"}"#
          + "\n\n")
    }
    if emptyPrefix {
      controller.yield(try delta(#"{"value":4"#, chat: false))
    } else if !phased {
      controller.yield(
        #"data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","phase":"final_answer"}}"#
          + "\n\n")
    }
    let next =
      heldPrefix
      ? #"data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","status":"completed"}}"#
        + "\n\n"
      : try delta("2}", chat: chat, phased: phased)
    try await assertFragments(
      ["4", "2"], schema: Double.generationSchema, chat: chat, controller: controller, afterFirst: next,
    )
  }

  @Test("A later Responses item cannot close an array while an earlier item is still writing a string")
  func interleavedEnvelopeItems() async throws {
    let controller = StubHTTPStreamController()
    controller.yield(try delta(#"{"value":[""#, chat: false))
    let remaining = #"""
      data: {"type":"response.output_text.delta","output_index":1,"phase":"final_answer","delta":"]}"}

      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","phase":"final_answer","content":[{"type":"output_text","text":"{\"value\":[\"x\""}]}}

      """#
    try await assertFragments(
      [#"[""#, #"x""#, "]"], schema: [String].generationSchema, chat: false, controller: controller,
      afterFirst: remaining + "\n",
    )
  }

  private func assertFragments(
    _ expected: [String], schema: GenerationSchema, chat: Bool, controller: StubHTTPStreamController,
    afterFirst: String,
  ) async throws {
    let transport = StubHTTPTransport([.controlledStream(controller: controller)])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let execution = ExecutionPolicy(sseIdleTimeout: .seconds(2), retryPolicy: .disabled)
    let request = LanguageModelExecutorGenerationRequest(
      id: UUID(), transcript: Transcript(entries: [.prompt(.init(segments: [.text(.init(content: "Value"))]))]),
      enabledTools: [], schema: schema, generationOptions: .init(), contextOptions: .init(),
      metadata: [:],
    )
    let channel = LanguageModelExecutorGenerationChannel()
    let done = completion(chat: chat)
    // Require the first fragment before closing its item and every fragment before response completion.
    let fragments = Mutex<[LanguageModelExecutorGenerationChannel.Event]>([])
    let reader = Task {
      var count = 0
      for try await event in channel where count < expected.count {
        fragments.withLock { $0.append(event) }
        count += 1
        if count == 1 { controller.yield(afterFirst) }
        if count == expected.count { controller.yield(done) }
      }
    }
    defer { reader.cancel() }
    if chat {
      let model = OpenAIChatCompletionsModel(id: "test", endpoint: endpoint, options: .init(execution: execution))
      try await OpenAIChatCompletionsModel.Executor(configuration: model.executorConfiguration)
        .respond(to: request, model: model, streamingInto: channel)
    } else {
      let model = OpenAIResponsesModel(id: "test", endpoint: endpoint, options: .init(execution: execution))
      try await OpenAIResponsesModel.Executor(configuration: model.executorConfiguration)
        .respond(to: request, model: model, streamingInto: channel)
    }
    let events = fragments.withLock { $0 }
    try #require(events.count == expected.count)
    for (event, text) in zip(events, expected) {
      let fragment = try await LanguageModelSession(model: FragmentModel(event: event)).respond(to: "Render")
      #expect(fragment.content == text)
    }
  }

  @Test(
    "An array split inside keys, escapes and nested values appears unwrapped in snapshots and replay",
    arguments: [true, false], [OpenAIConstraintEncoding.keywords, .descriptionHints],
  )
  func arrayReplay(chat: Bool, encoding: OpenAIConstraintEncoding) async throws {
    let array = #"[{"value":"a\"]}\\b\u0021","count":3,"extra":true}]"#
    let wrapped = " \n { \"v\\u0061lue\" : \(array) } \t"
    let fragments = try wrapped.unicodeScalars.map { try delta(String($0), chat: chat) }.joined()
    let transport = StubHTTPTransport([
      .stream(chunks: [Data((fragments + completion(chat: chat)).utf8)]), try reply("ok", chat: chat),
    ])
    let session = session(
      chat: chat, transport: transport, output: .jsonSchema(.init(constraintEncoding: encoding)),
    )
    let stream = session.streamResponse(to: "List entries", generating: [EnvelopeEntry].self)
    for try await snapshot in stream {
      if case .structure = snapshot.rawContent.kind { Issue.record("Exposed the outer object") }
    }
    let answer = try await stream.collect()
    #expect(answer.content.map(\.value) == [#"a"]}\b!"#])
    #expect(answer.content.map(\.count) == [3])
    let raw = try TestJSON.parse(Data(answer.rawContent.jsonString.utf8))
    #expect(raw[0]?["extra"] == .bool(true))

    try await session.respond(to: "Follow up")
    let requests = transport.recordedRequests
    try #require(requests.count == 2)
    let first = try TestJSON.parse(try #require(requests[0].body))
    let schema = chat ? first["response_format"]?["json_schema"]?["schema"] : first["text"]?["format"]?["schema"]
    #expect(schema?["properties"]?["value"]?["type"] == .string("array"))
    let followUp = try TestJSON.parse(try #require(requests[1].body))
    let messages = try #require(followUp[chat ? "messages" : "input"]?.arrayValue)
    let assistant = try #require(messages.first { $0["role"] == .string("assistant") })
    let text = try #require(chat ? assistant["content"]?.stringValue : assistant["content"]?[0]?["text"]?.stringValue)
    #expect(try TestJSON.parse(Data(text.utf8)) == TestJSON.parse(Data(array.utf8)))
  }
}
