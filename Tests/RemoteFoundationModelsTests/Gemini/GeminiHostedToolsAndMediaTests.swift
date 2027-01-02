import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing
import UniformTypeIdentifiers

@Generable
private struct GeminiGroundedReport {
  var title: String
}

private struct GeminiCalendarTool: Tool {
  var name = "get_calendar"
  let description = "Fetch calendar events."
  @Generable struct Arguments { var day: String }
  func call(arguments: Arguments) async throws -> String { "No events on \(arguments.day)" }
}

@Suite("Gemini Hosted Tools, Native Modalities & Zero-Duplicate Replay")
struct GeminiHostedToolsAndMediaTests {
  @Test("Completed Gemini usage remains visible when the runtime cannot deliver media", arguments: [false, true])
  func unsupportedMediaUsage(hosted: Bool) async throws {
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) { return }
    #endif
    let steps =
      hosted
      ? """
      {"type":"code_execution_result","call_id":"c","result":[{"type":"image","mime_type":"image/png","data":"AQIDBA=="}]},
      {"type":"model_output","content":[{"type":"text","text":"Here is the plot."}]}
      """
      : #"{"type":"model_output","content":[{"type":"audio","mime_type":"audio/l16","data":"AQIDBA=="}]}"#
    let payload = #"{"status":"completed","steps":[\#(steps)],"usage":{"total_input_tokens":7}}"#
    let transport = StubHTTPTransport([.json(body: payload)])
    let usage = Mutex<[Int]>([])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport)
      .interactionsModel(id: "m", hostedTools: hosted ? [.codeExecution] : []) {
        $0.responseFormats = [.text]
        $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } }
      }
    let controls = GeminiInteractionsModel.TurnControls(responseFormats: hosted ? .inherit : .set([.audio]))
    await #expect {
      _ = try await LanguageModelSession(model: model).respond(to: "Media", metadata: controls.requestMetadata)
    } throws: { error in
      guard case RemoteModelError.unsupportedEnvironment = error else { return false }
      return true
    }
    #expect(usage.withLock { $0 } == [7])
  }

  @Test("Gemini distinguishes omitted search options from explicit empty arrays and strings")
  func searchParameterPresence() async throws {
    let response = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
    let transport = StubHTTPTransport([response, response])
    let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: transport)
    for explicit in [false, true] {
      let model = endpoint.interactionsModel(
        id: "m",
        hostedTools: [
          .googleSearch(.init(searchTypes: explicit ? [] : nil)),
          .fileSearch(.init(fileSearchStoreNames: ["fileSearchStores/a"], metadataFilter: explicit ? "" : nil)),
        ],
      )
      try await LanguageModelSession(model: model).respond(to: "Search")
    }
    let omitted = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
    let explicit = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    #expect(omitted["tools"]?[0]?["search_types"] == nil)
    #expect(omitted["tools"]?[1]?["metadata_filter"] == nil)
    #expect(explicit["tools"]?[0]?["search_types"] == .array([]))
    #expect(explicit["tools"]?[1]?["metadata_filter"] == .string(""))
  }

  @Test("Gemini distinguishes omitted and empty model formats when inheriting or overriding them")
  func modelFormatPresence() async throws {
    let response = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
    let transport = StubHTTPTransport(Array(repeating: response, count: 3))
    let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: transport)
    let standard = endpoint.interactionsModel(id: "m")
    let empty = endpoint.interactionsModel(id: "m") { $0.options = .init(responseFormats: []) }
    #expect(standard.executorConfiguration != empty.executorConfiguration)
    try await LanguageModelSession(model: standard).respond(to: "Default")
    try await LanguageModelSession(model: empty).respond(
      to: "Inherit", metadata: GeminiInteractionsModel.TurnControls().requestMetadata,
    )
    try await LanguageModelSession(model: empty).respond(
      to: "Override", metadata: GeminiInteractionsModel.TurnControls(responseFormats: .set([.text])).requestMetadata,
    )
    await #expect {
      _ = try await LanguageModelSession(model: empty).respond(to: "Structured", generating: GeminiGroundedReport.self)
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }
    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 3)
    #expect(bodies[0]["response_format"] == nil)
    #expect(bodies[1]["response_format"] == .array([]))
    #expect(bodies[2]["response_format"] == .object(["type": .string("text")]))
  }

  @Test("Omitting Gemini formats suppresses only the model default, not a required text schema")
  func omitResponseFormats() async throws {
    let text = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
    let report =
      #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"{\"title\":\"OK\"}"}]}]}"#
    let transport = StubHTTPTransport([text, text, .json(body: report), text])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "m") {
      $0.responseFormats = [.audio]
      $0.speechConfig = .voices([.init(voice: "Kore")])
    }
    let session = LanguageModelSession(model: model)
    let omit = GeminiInteractionsModel.TurnControls(responseFormats: .omit)
    let empty = GeminiInteractionsModel.TurnControls(responseFormats: .set([]))
    try await session.respond(to: "Unspecified", metadata: omit.requestMetadata)
    try await session.respond(to: "Empty", metadata: empty.requestMetadata)
    let result = try await session.respond(
      to: "Report", generating: GeminiGroundedReport.self, metadata: omit.requestMetadata,
    )
    #expect(result.content.title == "OK")
    let inherit = GeminiInteractionsModel.TurnControls(responseFormats: .inherit)
    try await session.respond(to: "Default", metadata: inherit.requestMetadata)

    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 4)
    #expect(bodies[0]["response_format"] == nil)
    #expect(bodies[1]["response_format"] == .array([]))
    #expect(bodies[2]["response_format"]?["type"] == .string("text"))
    #expect(bodies[2]["response_format"]?["mime_type"] == .string("application/json"))
    #expect(bodies[2]["response_format"]?["schema"]?["properties"]?["title"] != nil)
    #expect(bodies[2]["generation_config"]?["speech_config"] == nil)
    #expect(bodies[3]["response_format"]?["type"] == .string("audio"))
    #expect(bodies[3]["generation_config"]?["speech_config"]?[0]?["voice"] == .string("Kore"))
  }

  @Test("Gemini image and audio overrides replace the model defaults for one turn only")
  func responseFormatOverrides() async throws {
    typealias Gemini = GeminiInteractionsModel
    let response = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
    let transport = StubHTTPTransport(Array(repeating: response, count: 5))
    let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: transport)
    let draw = Gemini.TurnControls(responseFormats: .set([.image(.init(aspectRatio: .ratio1x1))]))
    for defaults: [Gemini.ResponseFormat]? in [nil, []] {
      let model = endpoint.interactionsModel(id: "m") { $0.responseFormats = defaults }
      try await LanguageModelSession(model: model).respond(to: "Draw", metadata: draw.requestMetadata)
    }

    let model = endpoint.interactionsModel(id: "m") {
      $0.responseFormats = [.text]
      $0.speechConfig = .voices([.init(voice: "Kore")])
    }
    let session = LanguageModelSession(model: model)
    let speak = Gemini.TurnControls(responseFormats: .set([.audio]))
    for try await _ in session.streamResponse(to: "Speak", metadata: speak.requestMetadata) {}
    try await session.respond(to: "Draw", metadata: draw.requestMetadata)
    try await session.respond(to: "Back to text")

    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 5)
    for index in [0, 1, 3] {
      #expect(bodies[index]["response_format"] == .object(["type": .string("image"), "aspect_ratio": .string("1:1")]))
    }
    #expect(bodies[2]["response_format"] == .object(["type": .string("audio")]))
    #expect(bodies[2]["generation_config"]?["speech_config"]?[0]?["voice"] == .string("Kore"))
    #expect(bodies[2]["generation_config"]?["thinking_summaries"] == nil)
    #expect(bodies[3]["generation_config"]?["speech_config"] == nil)
    #expect(bodies[4]["response_format"] == .object(["type": .string("text")]))
    #expect(bodies[4]["generation_config"]?["thinking_summaries"] == .string("auto"))
  }

  @Test("Gemini speech overrides replace, omit and restore the model voice without changing audio output")
  func speechOverrides() async throws {
    typealias Gemini = GeminiInteractionsModel
    let response = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
    let transport = StubHTTPTransport(Array(repeating: response, count: 4))
    let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: transport)
    let model = endpoint.interactionsModel(id: "m") {
      $0.responseFormats = [.audio]
      $0.speechConfig = .voices([.init(voice: "Kore", language: "en-US")])
    }
    let session = LanguageModelSession(model: model)
    let speakers = Gemini.TurnControls(
      speechConfig: .set(.speakers([.init(speaker: "A", voice: "Puck"), .init(speaker: "B", voice: "Kore")]))
    )
    try await session.respond(to: "Dialogue", metadata: speakers.requestMetadata)
    try await session.respond(to: "Omit", metadata: Gemini.TurnControls(speechConfig: .omit).requestMetadata)
    try await session.respond(to: "Inherit")
    let empty = Gemini.TurnControls(responseFormats: .set([.audio]), speechConfig: .set(.voices([])))
    try await LanguageModelSession(model: endpoint.interactionsModel(id: "m")).respond(
      to: "Empty", metadata: empty.requestMetadata,
    )
    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 4)
    #expect(bodies.allSatisfy { $0["response_format"]?["type"] == .string("audio") })
    let speech = bodies.map { $0["generation_config"]?["speech_config"] }
    #expect(speech[0]?["speakers"]?[0]?["voice"] == .string("Puck"))
    #expect(speech[0]?["speakers"]?[1]?["speaker"] == .string("B"))
    #expect(speech[1] == nil)
    #expect(speech[2]?[0]?["voice"] == .string("Kore"))
    #expect(speech[2]?[0]?["language"] == .string("en-US"))
    #expect(speech[3] == .array([]))
  }

  @Test("Gemini preserves empty speech settings and explicitly empty per-turn formats")
  func mediaParameterPresence() async throws {
    let response = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
    let transport = StubHTTPTransport(Array(repeating: response, count: 3))
    let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: transport)
    for speech in [GeminiInteractionsModel.SpeechConfig.voices([]), .speakers([])] {
      let model = endpoint.interactionsModel(id: "m") {
        $0.responseFormats = [.audio]
        $0.speechConfig = speech
      }
      try await LanguageModelSession(model: model).respond(to: "Speak")
    }
    let model = endpoint.interactionsModel(id: "m") { $0.responseFormats = [.text, .image()] }
    let controls = GeminiInteractionsModel.TurnControls(responseFormats: .set([]))
    try await LanguageModelSession(model: model).respond(to: "Override", metadata: controls.requestMetadata)
    await #expect {
      _ = try await LanguageModelSession(model: model).respond(
        to: "Structured", generating: GeminiGroundedReport.self, metadata: controls.requestMetadata,
      )
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }
    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 3)
    #expect(bodies[0]["generation_config"]?["speech_config"] == .array([]))
    #expect(bodies[1]["generation_config"]?["speech_config"]?["speakers"] == .array([]))
    #expect(bodies[2]["response_format"] == .array([]))
  }

  @Test("Gemini allowed_tools rejects only selected names shared by active hosted and local tools")
  func ambiguousAllowedTool() async throws {
    let transport = StubHTTPTransport([try .sseFixture(named: "gemini-text-streaming.sse")])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport)
      .interactionsModel(id: "m", hostedTools: [.googleSearch()])
    let session = LanguageModelSession(model: model, tools: [GeminiCalendarTool(name: "google_search")])
    var controls = GeminiInteractionsModel.TurnControls(
      toolChoice: .allowedTools(mode: .validated, tools: ["google_search"])
    )
    await #expect {
      _ = try await session.respond(to: "Ambiguous", metadata: controls.requestMetadata)
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }
    try #require(transport.recordedRequests.isEmpty)
    controls.disabledHostedTools = [.googleSearch]
    try await session.respond(to: "Local only", metadata: controls.requestMetadata)
    let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
    #expect(body["generation_config"]?["tool_choice"]?["allowed_tools"]?["tools"] == .array([.string("google_search")]))
  }

  @Test("Gemini rejects explicit unsupported media types instead of labeling the original bytes PNG or PCM")
  func unsupportedMediaTypes() async throws {
    let unknownImage = #"{"type":"image","mime_type":"image/x-unknown","data":"AQIDBA=="}"#
    let steps = [
      #"{"type":"model_output","content":[\#(unknownImage)]}"#,
      #"{"type":"code_execution_result","call_id":"c","result":[\#(unknownImage)]}"#,
      #"{"type":"model_output","content":[{"type":"audio","mime_type":"audio/alaw","data":"AQIDBA=="}]}"#,
      #"{"type":"model_output","content":[{"type":"audio","mime_type":"audio/mulaw","data":"AQIDBA=="}]}"#,
      #"{"type":"model_output","content":[{"type":"audio","mime_type":"audio/ogg; codecs=speex","data":"T2dnUw=="}]}"#,
    ]
    for step in steps {
      let usage = Mutex<[Int]>([])
      let response = #"{"status":"completed","steps":[\#(step)],"usage":{"total_input_tokens":7}}"#
      let transport = StubHTTPTransport([.json(statusCode: 201, body: response)])
      let model = RemoteEndpoint.gemini(authentication: .none, transport: transport)
        .interactionsModel(id: "m", hostedTools: [.codeExecution]) {
          $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } }
        }
      await #expect {
        _ = try await LanguageModelSession(model: model).respond(to: "Media")
      } throws: { error in
        guard case RemoteModelError.incompatibleEndpoint(201, _, _) = error else { return false }
        return true
      }
      #expect(usage.withLock { $0 } == [7])
    }
  }

  @Test(
    "Gemini rejects malformed inline media despite accompanying text or a tool image URL",
    arguments: [
      #"{"type":"model_output","content":[{"type":"image","data":"AQ!ID"}]}"#,
      #"{"type":"code_execution_result","call_id":"c","result":[{"type":"image","data":"!!!!","url":"https://example.com/plot"}]}"#,
      #"{"type":"model_output","content":[{"type":"audio","data":"AQID"},{"type":"audio","data":"B"}]}"#,
      #"{"type":"model_output","content":[{"type":"audio","data":"AA=A"},{"type":"audio","data":"AQID"}]}"#,
    ],
  )
  func invalidInlineMedia(step: String) async throws {
    let payload = """
      {"status":"completed","steps":[{"type":"model_output","text":"Here"},\(step)],"usage":{"total_input_tokens":7}}
      """
    let usage = Mutex<[Int]>([])
    let transport = StubHTTPTransport([.json(statusCode: 201, body: payload)])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport)
      .interactionsModel(id: "m", hostedTools: [.codeExecution]) {
        $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } }
      }
    await #expect {
      _ = try await LanguageModelSession(model: model).respond(to: "Media")
    } throws: { error in
      guard case RemoteModelError.incompatibleEndpoint(201, _, _) = error else { return false }
      return true
    }
    #expect(usage.withLock { $0 } == [7])
  }

  @Test("Incomplete Gemini audio reports interruption after usage", arguments: [true, false], ["AQIDB", "AQIDBAUG"])
  func incompleteAudio(streaming: Bool, payload: String) async throws {
    let sse = """
      data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","data":"\(payload)"}}

      data: {"event_type":"step.stop","index":0}

      data: {"event_type":"interaction.completed","interaction":{"status":"incomplete","usage":{"total_input_tokens":7}}}

      """
    let body = """
      {"status":"incomplete","steps":[{"type":"model_output","content":[{"type":"audio","data":"\(payload)"}]}],"usage":{"total_input_tokens":7}}
      """
    let transport = StubHTTPTransport([streaming ? .stream(chunks: [Data(sse.utf8)]) : .json(body: body)])
    let usage = Mutex<[Int]>([])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "m") {
      $0.responseFormats = [.audio]
      $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } }
    }
    await #expect {
      _ = try await LanguageModelSession(model: model).respond(to: "Speak")
    } throws: { error in
      guard case RemoteModelError.responseInterrupted = error else { return false }
      return true
    }
    #expect(usage.withLock { $0 } == [7])
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    @Test("A completed Gemini audio step stays ahead of later output")
    func audioBeforeNextStep() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let sse = """
        data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","data":"AQI="}}

        data: {"event_type":"step.stop","index":0}

        data: {"event_type":"step.delta","index":1,"delta":{"type":"text","text":"Clip"}}

        data: {"event_type":"step.stop","index":1}

        data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}

        """
      let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
      let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "m")
      let result = try await LanguageModelSession(model: model).respond(to: "Speak")
      let outputs = result.transcriptEntries.compactMap { entry -> String? in
        switch entry {
        case .data(let data): data.content.base64EncodedString()
        case .response: "text"
        default: nil
        }
      }
      #expect(outputs == ["AQI=", "text"])
    }

    @Test("Gemini keeps the declared PCM layout across partial metadata and replays it on the next turn")
    func streamedPCMLayout() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let sse = """
        data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","mime_type":"audio/l16 ;rate=\\"16000\\"","data":"AQIDBA=="}}

        data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","mime_type":"audio/pcm;channels=2","data":"BQYHCA=="}}

        data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}

        """
      let transport = StubHTTPTransport([
        .stream(chunks: [Data(sse.utf8)]), try .sseFixture(named: "gemini-text-streaming.sse"),
      ])
      let model = RemoteEndpoint.gemini(authentication: .none, transport: transport)
        .interactionsModel(id: "m") { $0.responseFormats = [.audio] }
      let session = LanguageModelSession(model: model)
      let result = try await session.respond(to: "Speak")
      let entry = try #require(
        result.transcriptEntries.compactMap { entry -> Transcript.DataEntry? in
          if case .data(let data) = entry { return data }
          return nil
        }.first)
      let audio = try GeneratedAudio(entry)
      #expect(audio.sampleRate == 16_000)
      #expect(audio.channels == 2)
      #expect(audio.data == Data([1, 2, 3, 4, 5, 6, 7, 8]))
      try await session.respond(to: "Repeat")
      let request = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
      #expect(request["input"]?[1]?["content"]?[0]?["mime_type"] == .string(#"audio/l16 ;rate="16000";channels=2"#))
    }

    @Test(
      "Gemini replays the first explicit Opus declaration once, even when it arrives late", arguments: [false, true],
    )
    func streamedOpusReplay(mixed: Bool) async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let text = mixed ? #"data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Clip"}}"# : ""
      for (first, next) in [
        ("audio/ogg;v=1", "audio/ogg; codecs=opus"), ("audio/ogg;v=1; codecs=opus;codec=opus", "audio/ogg"),
      ] {
        let sse = """
          \(text)

          data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","mime_type":"\(first)","data":"T2dnUw=="}}

          data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","mime_type":"\(next)","data":"AAI="}}

          data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","mime_type":"audio/ogg;CODEC=\\"Opus\\";rate=48000;channels=2"}}

          data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}

          """
        let reply = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
        let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)]), reply, reply])
        let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: transport)
        let session = LanguageModelSession(model: endpoint.interactionsModel(id: "m"))
        try await session.respond(to: "Speak")
        try await session.respond(to: "Repeat")
        let request = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
        let blocks = try #require(request["input"]?[1]?["content"]?.arrayValue)
        let audio = try #require(blocks.last)
        #expect(audio["mime_type"] == .string("audio/ogg;v=1; codecs=opus;rate=48000;channels=2"))
        #expect(audio["data"] == .string("T2dnUwAC"))

        let disabled = endpoint.interactionsModel(id: "m") { $0.mediaReplay = .disabled }
        try await LanguageModelSession(model: disabled, transcript: session.transcript).respond(to: "Summarize")
        let body = String(decoding: try #require(transport.recordedRequests.last?.body), as: UTF8.self)
        #expect(!body.contains("T2dnUwAC"))
      }
    }

    @Test("Gemini rejects incompatible audio chunks and still reports completed usage")
    func conflictingPCMLayout() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      for conflict in [
        #""mime_type":"audio/pcm;rate=24000""#, #""sample_rate":24000"#, #""channels":2"#,
        #""mime_type":"audio/l16;channels=2""#, #""sample_rate":0"#,
      ] {
        let sse = """
          data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","mime_type":"audio/pcm;rate=16000","channels":1,"data":"AQIDBA=="}}

          data: {"event_type":"step.delta","index":0,"delta":{"type":"audio",\(conflict),"data":"BQYHCA=="}}

          data: {"event_type":"interaction.completed","interaction":{"status":"completed","usage":{"total_input_tokens":7}}}

          """
        let usage = Mutex<[Int]>([])
        let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
        let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "m") {
          $0.responseFormats = [.audio]
          $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } }
        }
        await #expect {
          _ = try await LanguageModelSession(model: model).respond(to: "Speak")
        } throws: { error in
          guard case RemoteModelError.incompatibleEndpoint(200, _, _) = error else { return false }
          return true
        }
        #expect(usage.withLock { $0 } == [7])
      }
    }

    private static func audioWithLateFormat(_ first: Data, _ last: Data, mimeType: String?) -> StubHTTPResponse {
      let field = mimeType.map { #","mime_type":"\#($0)""# } ?? #","mime_type":null"#
      let sse = """
        data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","data":"\(first.base64EncodedString())"}}

        data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","data":"\(last.base64EncodedString())"\(field)}}

        data: {"event_type":"step.stop","index":0}

        data: {"event_type":"interaction.completed","interaction":{"status":"completed","usage":{"total_input_tokens":7}}}

        """
      return .stream(statusCode: 201, chunks: [Data(sse.utf8)])
    }

    @Test("Gemini replays declared audio verbatim but checks its header when explicitly attached")
    func audioReplayVersusAttachment() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let wav = try GeneratedAudio(contentType: .remoteLinearPCM, data: Data([1, 0, 2, 0])).wavData()
      let transport = StubHTTPTransport([
        Self.audioWithLateFormat(wav.prefix(12), wav.dropFirst(12), mimeType: "audio/mpeg"),
        try .sseFixture(named: "gemini-text-streaming.sse"),
      ])
      let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "m")
      let session = LanguageModelSession(model: model)
      let result = try await session.respond(to: "Speak")
      let entry = try #require(
        result.transcriptEntries.compactMap { entry -> Transcript.DataEntry? in
          if case .data(let data) = entry { return data }
          return nil
        }.first)
      let audio = try GeneratedAudio(entry)
      #expect(audio.contentType == .mp3)
      #expect(audio.data == wav)
      try await session.respond(to: "Repeat")
      let request = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
      let replay = try #require(request["input"]?[1]?["content"]?[0])
      #expect(replay["mime_type"] == .string("audio/mpeg"))
      #expect(replay["data"] == .string(wav.base64EncodedString()))

      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: model).respond { Attachment(audio) }
      }
      #expect(transport.recordedRequests.count == 2)
    }

    @Test("Gemini maps late declarations without requiring or inferring a container header")
    func lateAudioFormat() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let bytes = Data("OggS".utf8)
      let cases: [(String?, UTType)] = [
        ("audio/wav", .wav),
        ("audio/ogg_opus", try #require(UTType("org.xiph.ogg-audio"))),
        ("audio/flac", try #require(UTType("org.xiph.flac"))),
        ("audio/mp4", .mpeg4Audio),
        ("audio/aac", try #require(UTType("public.aac-audio"))),
        ("audio/l16", .remoteLinearPCM),
        (nil, .remoteLinearPCM),
      ]
      for (mime, expectedType) in cases {
        let transport = StubHTTPTransport([
          Self.audioWithLateFormat(bytes.prefix(2), bytes.dropFirst(2), mimeType: mime),
          try .sseFixture(named: "gemini-text-streaming.sse"),
        ])
        let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "m") {
          $0.responseFormats = [.audio]
        }
        let session = LanguageModelSession(model: model)
        let result = try await session.respond(to: "Speak")
        let entries = result.transcriptEntries.compactMap { entry -> Transcript.DataEntry? in
          if case .data(let data) = entry { return data }
          return nil
        }
        try #require(entries.count == 1)
        let audio = try GeneratedAudio(entries[0])
        #expect(audio.contentType == expectedType)
        #expect(audio.data == bytes)
        try await session.respond(to: "Repeat")
        let request = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
        let replay = try #require(request["input"]?[1]?["content"]?[0])
        #expect(replay["mime_type"] == .string(mime ?? "audio/pcm"))
        #expect(replay["data"] == .string(bytes.base64EncodedString()))
      }
    }

    @Test("Streamed Gemini audio preserves Ogg Opus through untyped deltas and rejects a conflicting format")
    func streamedAudioFormat() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      func session(firstMIME: String, lastMIME: String?) -> LanguageModelSession {
        let lastField = lastMIME.map { #","mime_type":"\#($0)""# } ?? ""
        let sse = """
          data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","mime_type":"\(firstMIME)","data":"T2dnUw=="}}

          data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","data":"AAI="\(lastField)}}

          data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}

          """
        let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
        let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "m") {
          $0.responseFormats = [.audio]
        }
        return LanguageModelSession(model: model)
      }
      let result = try await session(firstMIME: "audio/ogg_opus", lastMIME: nil).respond(to: "Opus")
      let entry = try #require(
        result.transcriptEntries.compactMap { entry -> Transcript.DataEntry? in
          if case .data(let data) = entry { return data }
          return nil
        }.first)
      let audio = try GeneratedAudio(entry)
      #expect(audio.contentType.identifier == "org.xiph.ogg-audio")
      #expect(audio.data == Data([0x4F, 0x67, 0x67, 0x53, 0, 2]))
      #expect(audio.bitsPerSample == nil)
      try await session(firstMIME: "audio/ogg; codecs=opus", lastMIME: nil).respond(to: "Opus")
      for (firstMIME, lastMIME) in [
        ("audio/unknown", "audio/l16"), ("audio/ogg_opus", "audio/l16"),
        ("audio/ogg;codec=opus", "audio/ogg;codecs=speex"),
      ] {
        await #expect {
          _ = try await session(firstMIME: firstMIME, lastMIME: lastMIME).respond(to: "Conflicting")
        } throws: { error in
          guard case RemoteModelError.incompatibleEndpoint(200, _, _) = error else { return false }
          return true
        }
      }
    }

    @Test(
      "Gemini stateless multi-turn image editing replays thought + coalesced text/image step without duplicating bytes in Transcript"
    )
    func geminiZeroDuplicateImageReplayAndMediaReplayToggle() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xAA, 0xBB, 0xCC, 0xDD])
      let pngB64 = pngBytes.base64EncodedString()
      let png2Bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x11, 0x22, 0x33, 0x44])
      let png2B64 = png2Bytes.base64EncodedString()

      let turn1SSE = """
        event: step.start
        data: {"event_type":"step.start","index":0,"step":{"type":"thought","signature":"sig_img_1"}}

        event: step.stop
        data: {"event_type":"step.stop","index":0}

        event: step.start
        data: {"event_type":"step.start","index":1,"step":{"type":"model_output"}}

        event: step.delta
        data: {"event_type":"step.delta","index":1,"delta":{"type":"text","text":"Here is your poster."}}

        event: step.delta
        data: {"event_type":"step.delta","index":1,"delta":{"type":"image","mime_type":"image/png ; version=1","data":"\(pngB64)"}}

        event: step.delta
        data: {"event_type":"step.delta","index":1,"delta":{"type":"text","text":" And variant B."}}

        event: step.delta
        data: {"event_type":"step.delta","index":1,"delta":{"type":"image","mime_type":"image/png","data":"\(png2B64)"}}

        event: step.stop
        data: {"event_type":"step.stop","index":1}

        event: interaction.completed
        data: {"event_type":"interaction.completed","interaction":{"status":"completed","usage":{"total_input_tokens":15,"total_output_tokens":40,"total_thought_tokens":5}}}

        """

      let turn2SSE = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
      let transport = StubHTTPTransport([.stream(chunks: [Data(turn1SSE.utf8)]), turn2SSE, turn2SSE])
      let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: transport)
      let model = endpoint.interactionsModel(
        id: "gemini-3-pro-image",
        configure: {
          $0.options = .init(
            responseFormats: [.text, .image(.init(aspectRatio: .ratio16x9, imageSize: .size2K, mimeType: .png))]
          )
        },
      )

      let session = LanguageModelSession(model: model)
      let r1 = try await session.respond(to: "Create a poster")
      #expect(r1.content == "Here is your poster. And variant B.")

      // Verify persisted Transcript stores each image base64 ONLY ONCE (in DataEntry.content, not Response metadata).
      let encodedTranscript = String(decoding: try JSONEncoder().encode(session.transcript), as: UTF8.self)
      #expect(encodedTranscript.components(separatedBy: pngB64).count - 1 == 1)
      #expect(encodedTranscript.components(separatedBy: png2B64).count - 1 == 1)

      // Turn 2: replays thought(signature) + single model_output preserving exact [text A, image A, text B, image B] order!
      try await session.respond(to: "Make the sky purple")
      let body2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
      let input2 = try #require(body2["input"]?.arrayValue)
      try #require(input2.count == 4)
      #expect(input2[1]["type"] == .string("thought"))
      #expect(input2[1]["signature"] == .string("sig_img_1"))
      #expect(input2[2]["type"] == .string("model_output"))
      let blocks = try #require(input2[2]["content"]?.arrayValue)
      try #require(blocks.count == 4)
      #expect(blocks[0]["type"] == .string("text"))
      #expect(blocks[0]["text"] == .string("Here is your poster."))
      #expect(blocks[1]["type"] == .string("image"))
      #expect(blocks[1]["mime_type"] == .string("image/png ; version=1"))
      #expect(blocks[1]["data"] == .string(pngB64))
      #expect(blocks[2]["type"] == .string("text"))
      #expect(blocks[2]["text"] == .string(" And variant B."))
      #expect(blocks[3]["type"] == .string("image"))
      #expect(blocks[3]["data"] == .string(png2B64))

      // Turn 3 with mediaReplay: .disabled omits historical image bytes.
      let noMediaModel = endpoint.interactionsModel(
        id: "gemini-3-pro-image",
        configure: { $0.options = .init(mediaReplay: .disabled) },
      )
      let sessionNoMedia = LanguageModelSession(model: noMediaModel, transcript: session.transcript)
      try await sessionNoMedia.respond(to: "Summarize")
      let body3 = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
      let serializedBody3 = String(decoding: try #require(transport.recordedRequests[2].body), as: UTF8.self)
      #expect(!serializedBody3.contains(pngB64))
      #expect(body3["store"] == .bool(false))

      // Removing `.vision` rejects replaying historical image steps before network dispatch.
      let noVisionModel = RemoteEndpoint.gemini(authentication: .none, transport: StubHTTPTransport())
        .interactionsModel(
          id: "gemini-3-pro-image",
          support: .init(capabilities: [.reasoning, .toolCalling], dataOutputs: [.image(.png)]),
        )
      let noVisionSession = LanguageModelSession(model: noVisionModel, transcript: session.transcript)
      await #expect(throws: LanguageModelError.self) {
        try await noVisionSession.respond(to: "Edit")
      }
    }

    @Test("Gemini pure-audio TTS streaming buffers PCM chunks into one GeneratedAudio with empty response bridge")
    func geminiPureAudioStreaming() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let pcm1 = Data([1, 0, 2, 0])
      let pcm2 = Data([3, 0, 4, 0])
      let ttsSSE = """
        event: step.start
        data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

        event: step.delta
        data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","mime_type":"audio/pcm;rate=24000","data":"\(pcm1.base64EncodedString())","channels":1}}

        event: step.delta
        data: {"event_type":"step.delta","index":0,"delta":{"type":"audio","mime_type":"audio/pcm;rate=24000","data":"\(pcm2.base64EncodedString())","sample_rate":24000,"channels":1}}

        event: step.stop
        data: {"event_type":"step.stop","index":0}

        event: interaction.completed
        data: {"event_type":"interaction.completed","interaction":{"status":"completed","usage":{"total_input_tokens":6,"total_output_tokens":30}}}

        """

      let transport = StubHTTPTransport([.stream(chunks: [Data(ttsSSE.utf8)])])
      let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
        id: "gemini-3.8-flash-tts",
        configure: {
          $0.options = .init(
            responseFormats: [.audio],
            speechConfig: .voices([.init(voice: "Kore", language: "en-US")]),
          )
        },
      )

      let resp = try await LanguageModelSession(model: model).respond(to: "Speak softly")
      #expect(resp.content == "")
      #expect(resp.usage.output.totalTokenCount == 30)

      let sent = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
      #expect(sent["response_format"]?["type"] == .string("audio"))
      #expect(sent["generation_config"]?["speech_config"]?[0]?["voice"] == .string("Kore"))
      #expect(sent["generation_config"]?["thinking_summaries"] == nil)

      let audioEntries = resp.transcriptEntries.compactMap { entry -> Transcript.DataEntry? in
        if case .data(let d) = entry { return d }
        return nil
      }
      try #require(audioEntries.count == 1)
      let audio = try GeneratedAudio(audioEntries[0])
      #expect(audio.contentType == .remoteLinearPCM)
      #expect(audio.data == pcm1 + pcm2)
      #expect(audio.sampleRate == 24_000)
      #expect(audio.channels == 1)
      #expect(try audio.wavData().count == 44 + 8)
    }

    @Test("Gemini hosted tools, code_execution inline image, UTF-8 byte citations, and combo tool_choice/schema rules")
    func geminiHostedToolsComboAndCitations() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let plotBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x77])
      let text = "东京天气晴朗"
      // UTF-8 byte range for "天气": "东京" = 6 bytes, "天气" = 6 bytes -> 6..<12
      let unaryJSON = """
        {
          "interaction": {
            "status": "completed",
            "usage": {"total_input_tokens": 12, "total_output_tokens": 18},
            "steps": [
              {"type": "google_search_call", "id": "gs_1", "arguments": {"queries": ["Tokyo weather"]}, "signature": "sig_gs"},
              {"type": "google_search_result", "call_id": "gs_1", "result": [{"url": "https://weather.example", "title": "Weather"}], "is_error": false},
              {"type": "code_execution_call", "id": "ce_1", "arguments": {"language": "python", "code": "plot()"}},
              {"type": "code_execution_result", "call_id": "ce_1", "result": [{"type": "text", "text": "ok"}, {"type": "image", "mime_type": "image/png", "data": "\(plotBytes.base64EncodedString())"}], "is_error": false},
              {"type": "model_output", "content": [{"type": "text", "text": "\(text)", "annotations": [{"type": "url_citation", "url": "https://weather.example", "title": "Weather", "start_index": 6, "end_index": 12}]}]}
            ]
          }
        }
        """

      let transport = StubHTTPTransport([.json(statusCode: 200, body: unaryJSON)])
      let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
        id: "gemini-3-pro",
        hostedTools: [.googleSearch(), .codeExecution, .urlContext],
        configure: { $0.options = .init(responseFormats: [.text, .image()]) },
      )

      // Combined local Tool + hosted tools omits `tool_choice` (letting server use `"validated"`).
      let session = LanguageModelSession(model: model, tools: [GeminiCalendarTool()])
      let resp = try await session.respond(
        to: "Check weather",
        metadata: GeminiInteractionsModel.TurnControls(disabledHostedTools: [.urlContext]).requestMetadata,
      )
      #expect(resp.content == text)

      let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
      #expect(body["generation_config"]?["tool_choice"] == nil)
      let toolTypes = try #require(body["tools"]?.arrayValue).compactMap { $0["type"]?.stringValue }
      #expect(toolTypes == ["function", "google_search", "code_execution"])

      var hostedOutputs: [HostedToolOutput] = []
      var images: [GeneratedImage] = []
      var citationsList: [ResponseCitations] = []
      for entry in resp.transcriptEntries {
        guard case .data(let d) = entry else { continue }
        if d.contentType == .remoteHostedToolOutput {
          hostedOutputs.append(try HostedToolOutput(d))
        } else if d.contentType.conforms(to: .image) {
          images.append(try GeneratedImage(d))
        } else if d.contentType == .remoteResponseCitations {
          citationsList.append(try ResponseCitations(d))
        }
      }
      #expect(hostedOutputs.count == 2)
      try #require(images.count == 1)
      #expect(images[0].data == plotBytes)
      #expect(images[0].source == .codeExecution)
      try #require(citationsList.count == 1)
      let range = try #require(citationsList[0].citations.first?.range(in: text))
      #expect(String(text[range]) == "天气")

      // Streamed hosted tool step.delta events populate call arguments and execution logs cleanly.
      let streamedCodeSSE = """
        event: step.start
        data: {"event_type":"step.start","index":0,"step":{"id":"ce_sse_1","type":"code_execution_call"}}

        event: step.delta
        data: {"event_type":"step.delta","index":0,"delta":{"type":"code_execution_call","arguments":{"language":"python","code":"print(6 * 7)"}}}

        event: step.stop
        data: {"event_type":"step.stop","index":0}

        event: step.start
        data: {"event_type":"step.start","index":1,"step":{"call_id":"ce_sse_1","type":"code_execution_result"}}

        event: step.delta
        data: {"event_type":"step.delta","index":1,"delta":{"type":"code_execution_result","result":"42\\n","is_error":false}}

        event: step.stop
        data: {"event_type":"step.stop","index":1}

        event: step.start
        data: {"event_type":"step.start","index":2,"step":{"type":"model_output"}}

        event: step.delta
        data: {"event_type":"step.delta","index":2,"delta":{"type":"text","text":"42"}}

        event: step.stop
        data: {"event_type":"step.stop","index":2}

        event: interaction.completed
        data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}

        """
      let sseCodeTransport = StubHTTPTransport([.stream(chunks: [Data(streamedCodeSSE.utf8)])])
      let sseCodeModel = RemoteEndpoint.gemini(authentication: .none, transport: sseCodeTransport).interactionsModel(
        id: "gemini-3.1-flash-lite",
        hostedTools: [.codeExecution],
      )
      let sseCodeResp = try await LanguageModelSession(model: sseCodeModel).respond(to: "6*7")
      let sseExec = try #require(
        sseCodeResp.transcriptEntries.compactMap { entry -> HostedToolOutput.CodeExecution? in
          guard case .data(let d) = entry, d.contentType == .remoteHostedToolOutput,
            let out = try? HostedToolOutput(d),
            case .codeExecution(let exec) = out.kind
          else { return nil }
          return exec
        }.first
      )
      #expect(sseExec.language == "python")
      #expect(sseExec.code == "print(6 * 7)")
      #expect(sseExec.logs == ["42\n"])

      // Fail-fast guards before auth:
      let failAuth = RemoteAuthentication.apiKey {
        Issue.record("Must fail before auth")
        throw CancellationError()
      }
      // 1. streaming + hostedTools rejected.
      let conflictStream = RemoteEndpoint.gemini(authentication: failAuth, transport: StubHTTPTransport())
        .interactionsModel(
          id: "gemini-3-pro",
          hostedTools: [.googleSearch()],
          configure: { $0.options = .init(functionCallArguments: .streaming) },
        )
      do {
        try await LanguageModelSession(model: conflictStream).respond(to: "Hi")
        Issue.record("Expected invalidRequest")
      } catch RemoteModelError.invalidRequest {
        // expected
      }
      // 1b. Duplicate hosted tool kinds rejected as invalidConfiguration.
      let duplicateHosted = RemoteEndpoint.gemini(authentication: failAuth, transport: StubHTTPTransport())
        .interactionsModel(
          id: "gemini-3-pro",
          hostedTools: [.googleSearch(), .googleSearch()],
        )
      do {
        try await LanguageModelSession(model: duplicateHosted).respond(to: "Hi")
        Issue.record("Expected invalidConfiguration")
      } catch RemoteModelError.invalidConfiguration {
        // expected
      }
      // 2. Structured output with pure [.image] format rejected.
      let pureImageModel = RemoteEndpoint.gemini(authentication: failAuth, transport: StubHTTPTransport())
        .interactionsModel(
          id: "gemini-3-pro-image",
          configure: { $0.options = .init(responseFormats: [.image()]) },
        )
      do {
        try await LanguageModelSession(model: pureImageModel).respond(
          to: "Report", generating: GeminiGroundedReport.self,
        )
        Issue.record("Expected invalidRequest")
      } catch RemoteModelError.invalidRequest {
        // expected
      }
      // 3. Structured output with [.text, .image()] merges schema into `.text` modality.
      let structuredTransport = StubHTTPTransport([
        .json(
          statusCode: 200,
          body:
            #"{"interaction":{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"{\"title\":\"OK\"}"}]}]}}"#,
        )
      ])
      let mergedModel = RemoteEndpoint.gemini(authentication: .none, transport: structuredTransport).interactionsModel(
        id: "gemini-3-pro-image",
        configure: { $0.responseFormats = [.text] },
      )
      let report = try await LanguageModelSession(model: mergedModel).respond(
        to: "Report", generating: GeminiGroundedReport.self,
        metadata: GeminiInteractionsModel.TurnControls(responseFormats: .set([.text, .image()])).requestMetadata,
      )
      #expect(report.content.title == "OK")
      let mergedBody = try TestJSON.parse(try #require(structuredTransport.recordedRequests.first?.body))
      #expect(mergedBody["response_format"]?[0]?["type"] == .string("text"))
      #expect(mergedBody["response_format"]?[0]?["mime_type"] == .string("application/json"))
      #expect(mergedBody["response_format"]?[1]?["type"] == .string("image"))
    }

    @Test(
      "Gemini unary annotations do not duplicate, code_execution images avoid byte duplication and honor mediaReplay/.vision, and Google Maps ignores JSON null"
    )
    func geminiUnaryAnnotationsCodeExecImageReplayAndGoogleMaps() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let plotBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x55, 0x66])
      let plotB64 = plotBytes.base64EncodedString()
      let unaryJSON = """
        {
          "interaction": {
            "status": "completed",
            "steps": [
              {"type": "google_maps_call", "id": "gm_1", "arguments": {"query": "coffee"}},
              {"type": "google_maps_result", "call_id": "gm_1", "result": [
                {"widget_context_token": "tok_1", "title": null, "url": null, "place_id": null},
                {"uri": "https://maps.example/1"}
              ], "is_error": false},
              {"type": "code_execution_call", "id": "ce_1", "arguments": {"language": "python", "code": "plot()"}},
              {"type": "code_execution_result", "call_id": "ce_1", "result": [
                {"type": "text", "text": "done"},
                {"type": "image", "mime_type": "image/png", "data": "\(plotB64)"}
              ], "is_error": false},
              {"type": "model_output", "content": [
                {"type": "text", "text": "地图: "},
                {"type": "text", "text": "Coffee", "annotations": [
                  {"type": "url_citation", "url": "https://coffee.example", "title": "Coffee", "start_index": 0, "end_index": 6},
                  {"type": "url_citation", "url": "https://overflow.example", "title": "Overflow", "start_index": \(Int.max), "end_index": \(Int.max)}
                ]}
              ]}
            ]
          }
        }
        """
      let turn2SSE = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
      let transport = StubHTTPTransport([.json(body: unaryJSON), turn2SSE, turn2SSE])
      let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: transport)
      let model = endpoint.interactionsModel(
        id: "gemini-3.5-flash",
        hostedTools: [.googleMaps(), .codeExecution],
      )
      let session = LanguageModelSession(model: model)
      let r1 = try await session.respond(to: "Plot coffee")

      // Google Maps must omit null-only ghost place and retain uri-only place.
      let mapsOutput = try #require(
        r1.transcriptEntries.compactMap { entry -> HostedToolOutput.GoogleMaps? in
          guard case .data(let d) = entry, d.contentType == .remoteHostedToolOutput,
            let out = try? HostedToolOutput(d),
            case .googleMaps(let maps) = out.kind
          else { return nil }
          return maps
        }.first
      )
      #expect(mapsOutput.widgetContextToken == "tok_1")
      #expect(mapsOutput.places.count == 1)
      #expect(mapsOutput.places[0].url == "https://maps.example/1")

      // Persisted Transcript must store code_execution image bytes ONLY ONCE.
      let transcriptJSON = String(decoding: try JSONEncoder().encode(session.transcript), as: UTF8.self)
      #expect(transcriptJSON.components(separatedBy: plotB64).count - 1 == 1)

      // Turn 2 replays single (non-duplicated) annotation and rehydrates code_execution image bytes.
      let multiBlockCit = try #require(
        r1.transcriptEntries.compactMap { entry -> ResponseCitations? in
          guard case .data(let d) = entry, d.contentType == .remoteResponseCitations else { return nil }
          return try? ResponseCitations(d)
        }.first
      )
      let coffeeSpan = try #require(multiBlockCit.citations.first?.range(in: r1.content))
      #expect(String(r1.content[coffeeSpan]) == "Coffee")

      try await session.respond(to: "Continue")
      let body2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
      let input2 = try #require(body2["input"]?.arrayValue)
      let modelOutput2 = try #require(input2.first { $0["type"] == .string("model_output") })
      #expect(modelOutput2["content"]?[1]?["annotations"]?.arrayValue?.count == 2)
      let codeResult2 = try #require(input2.first { $0["type"] == .string("code_execution_result") })
      #expect(codeResult2["result"]?[1]?["data"] == .string(plotB64))

      // With mediaReplay: .disabled, code_execution image bytes are omitted on replay.
      let disabledMedia = endpoint.interactionsModel(
        id: "gemini-3.5-flash",
        configure: { $0.options = .init(mediaReplay: .disabled) },
      )
      try await LanguageModelSession(model: disabledMedia, transcript: session.transcript).respond(to: "Again")
      let rawBody3 = String(decoding: try #require(transport.recordedRequests[2].body), as: UTF8.self)
      #expect(!rawBody3.contains(plotB64))

      // Without `.vision`, replaying code_execution inline image throws unsupportedTranscriptContent before auth.
      let noVision = RemoteEndpoint.gemini(authentication: .none, transport: StubHTTPTransport()).interactionsModel(
        id: "gemini-3.5-flash",
        support: .init(capabilities: [.reasoning, .toolCalling], dataOutputs: [.citations, .hostedToolOutputs]),
      )
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: noVision, transcript: session.transcript).respond(to: "No vision")
      }
    }
  #endif

  @Test("Gemini TurnControls validate conflicts/authorization and omit dangling tool_choice on OS 27.0+")
  func geminiTurnControlsAndRetryRollback() async throws {
    let failAuth = RemoteAuthentication.apiKey {
      Issue.record("Invalid Gemini TurnControls must fail before auth")
      throw CancellationError()
    }
    let restricted = RemoteEndpoint.gemini(authentication: failAuth, transport: StubHTTPTransport()).interactionsModel(
      id: "gemini-3.5-flash",
      hostedTools: [.googleSearch()],
      configure: { $0.options = .init(responseFormats: [.text]) },
    )
    // Format overrides do not grant access to unconfigured hosted tools.
    do {
      try await LanguageModelSession(model: restricted).respond(
        to: "Draw",
        metadata: GeminiInteractionsModel.TurnControls(
          toolChoice: .allowedTools(mode: .validated, tools: ["google_maps"]), responseFormats: .set([.image()]),
        ).requestMetadata,
      )
      Issue.record("Expected invalidRequest")
    } catch RemoteModelError.invalidRequest {
      // expected
    }
    // Disabling all authorized hosted tools contradicts explicit `.required`.
    do {
      try await LanguageModelSession(model: restricted).respond(
        to: "Search",
        options: GenerationOptions(toolCallingMode: .required),
        metadata: GeminiInteractionsModel.TurnControls(disabledHostedTools: [.googleSearch]).requestMetadata,
      )
      Issue.record("Expected invalidRequest")
    } catch RemoteModelError.invalidRequest {
      // expected
    }
    do {
      try await LanguageModelSession(model: restricted).respond(
        to: "Corrupt",
        metadata: ["rfm.gemini.interactions.turn_controls": "not-json"],
      )
      Issue.record("Expected invalidRequest for corrupted Gemini TurnControls")
    } catch RemoteModelError.invalidRequest {
      // expected
    }

    // Disallowed + TurnControls(toolChoice: .disallowed) omits BOTH `tools` and `generation_config.tool_choice`.
    let cleanTransport = StubHTTPTransport([
      try .sseFixture(named: "gemini-text-streaming.sse"),
      try .sseFixture(named: "gemini-text-streaming.sse"),
      try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: cleanTransport).interactionsModel(
      id: "gemini-3.5-flash",
      hostedTools: [.googleSearch()],
    )
    let session = LanguageModelSession(model: model, tools: [GeminiCalendarTool()])
    try await session.respond(
      to: "No tools",
      options: GenerationOptions(toolCallingMode: .disallowed),
      metadata: GeminiInteractionsModel.TurnControls(toolChoice: .disallowed).requestMetadata,
    )
    let bodyNone = try TestJSON.parse(try #require(cleanTransport.recordedRequests[0].body))
    #expect(bodyNone["tools"] == nil)
    #expect(bodyNone["generation_config"]?["tool_choice"] == nil)

    // Explicit `toolCallingMode: .allowed` with local + hosted tools also omits `tool_choice` (server `"validated"`).
    try await session.respond(
      to: "Allowed combo",
      options: GenerationOptions(toolCallingMode: .allowed),
    )
    let bodyAllowedCombo = try TestJSON.parse(try #require(cleanTransport.recordedRequests[1].body))
    #expect(bodyAllowedCombo["generation_config"]?["tool_choice"] == nil)

    // Explicit `.allowedTools` encodes cleanly.
    try await session.respond(
      to: "Allowed",
      metadata: GeminiInteractionsModel.TurnControls(
        toolChoice: .allowedTools(mode: .validated, tools: ["get_calendar", "google_search"])
      ).requestMetadata,
    )
    let bodyAllowed = try TestJSON.parse(try #require(cleanTransport.recordedRequests[2].body))
    #expect(bodyAllowed["generation_config"]?["tool_choice"]?["allowed_tools"]?["mode"] == .string("validated"))

    // Pre-commit retry rollback discards failed attempt's pending hosted calls & annotations.
    if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
      let failedAttemptSSE = """
        event: step.start
        data: {"event_type":"step.start","index":0,"step":{"id":"stale_call","type":"google_search_call","arguments":{"queries":["stale"]}}}

        event: step.stop
        data: {"event_type":"step.stop","index":0}

        event: interaction.completed
        data: {"event_type":"interaction.completed","interaction":{"status":"failed"}}

        """
      let goodAttemptSSE = """
        event: step.start
        data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

        event: step.delta
        data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"First "}}

        event: step.stop
        data: {"event_type":"step.stop","index":0}

        event: step.start
        data: {"event_type":"step.start","index":1,"step":{"type":"model_output"}}

        event: step.delta
        data: {"event_type":"step.delta","index":1,"delta":{"type":"text","text":"Second"}}

        event: step.delta
        data: {"event_type":"step.delta","index":1,"delta":{"type":"text_annotation_delta","annotations":[{"type":"url_citation","url":"https://second.example","title":"Second","start_index":0,"end_index":6}]}}

        event: step.stop
        data: {"event_type":"step.stop","index":1}

        event: interaction.completed
        data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}

        """
      let retryTransport = StubHTTPTransport([
        .stream(chunks: [Data(failedAttemptSSE.utf8)]),
        .stream(chunks: [Data(goodAttemptSSE.utf8)]),
      ])
      let retryModel = RemoteEndpoint.gemini(authentication: .none, transport: retryTransport).interactionsModel(
        id: "gemini-3.5-flash",
        hostedTools: [.googleSearch()],
        configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 1))) },
      )
      let resp = try await LanguageModelSession(model: retryModel).respond(to: "Go")
      #expect(resp.content == "First Second")
      #if canImport(FoundationModels, _version: 2.1.14)
        let hostedCount = resp.transcriptEntries.count { entry in
          if case .data(let d) = entry, d.contentType == .remoteHostedToolOutput { return true }
          return false
        }
        #expect(hostedCount == 0)
        let citEntry = try #require(
          resp.transcriptEntries.compactMap { entry -> ResponseCitations? in
            guard case .data(let d) = entry, d.contentType == .remoteResponseCitations else { return nil }
            return try? ResponseCitations(d)
          }.first
        )
        let span = try #require(citEntry.citations.first?.range(in: resp.content))
        #expect(String(resp.content[span]) == "Second")
      #endif

      // Failing continuation hop after structured annotation replacement rolls back cleanly without trapping.
      let hop1SSE = """
        event: step.start
        data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

        event: step.delta
        data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"{\\"title\\":\\"Hop1\\"}"}}

        event: step.delta
        data: {"event_type":"step.delta","index":0,"delta":{"type":"text_annotation_delta","annotations":[{"type":"url_citation","url":"https://hop1.example","title":"Hop1","start_index":0,"end_index":4}]}}

        event: step.stop
        data: {"event_type":"step.stop","index":0}

        event: interaction.completed
        data: {"event_type":"interaction.completed","interaction":{"status":"requires_continuation","continuation_token":"tok_2"}}

        """
      let hop2FailSSE = """
        event: step.start
        data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

        event: step.delta
        data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"{\\"title\\":\\"Hop2\\"}"}}

        event: step.stop
        data: {"event_type":"step.stop","index":0}

        event: error
        data: {"event_type":"error","error":{"code":"internal","message":"boom"}}

        """
      let hopFailTransport = StubHTTPTransport([
        .stream(chunks: [Data(hop1SSE.utf8)]),
        .stream(chunks: [Data(hop2FailSSE.utf8)]),
      ])
      let hopFailModel = RemoteEndpoint.gemini(authentication: .none, transport: hopFailTransport).interactionsModel(
        id: "gemini-3.5-flash",
        configure: { $0.options = .init(execution: .init(retryPolicy: .disabled), maxContinuations: 2) },
      )
      await #expect(throws: RemoteModelError.self) {
        try await LanguageModelSession(model: hopFailModel).respond(
          to: "Report", generating: GeminiGroundedReport.self,
        )
      }

      // Gemini response validation rejects function calls excluded by TurnControls before Tool.call runs.
      let forbiddenGeminiJSON = """
        {"interaction":{"status":"requires_action","steps":[{"type":"function_call","id":"fc_g1","name":"get_calendar","arguments":{"day":"today"}}]}}
        """
      let forbidGeminiModel = RemoteEndpoint.gemini(
        authentication: .none, transport: StubHTTPTransport([.json(body: forbiddenGeminiJSON)]),
      ).interactionsModel(
        id: "gemini-3.5-flash",
        hostedTools: [.googleSearch()],
      )
      await #expect(throws: GeneratedContent.ParsingError.self) {
        try await LanguageModelSession(model: forbidGeminiModel, tools: [GeminiCalendarTool()]).respond(
          to: "Only search",
          metadata: GeminiInteractionsModel.TurnControls(
            toolChoice: .allowedTools(mode: .validated, tools: ["google_search"])
          ).requestMetadata,
        )
      }
    }
  }
}
