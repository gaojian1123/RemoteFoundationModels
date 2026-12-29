import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Testing
import UniformTypeIdentifiers

@Generable
private struct GeminiGroundedReport {
  var title: String
}

private struct GeminiCalendarTool: Tool {
  let name = "get_calendar"
  let description = "Fetch calendar events."
  @Generable struct Arguments { var day: String }
  func call(arguments: Arguments) async throws -> String { "No events on \(arguments.day)" }
}

@Suite("Gemini Hosted Tools, Native Modalities & Zero-Duplicate Replay")
struct GeminiHostedToolsAndMediaTests {
  #if canImport(FoundationModels, _version: 2.1.14)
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
        data: {"event_type":"step.delta","index":1,"delta":{"type":"image","mime_type":"image/png","data":"\(pngB64)"}}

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
            responseFormats: [.text, .image(.init(aspectRatio: "16:9", imageSize: .size2K, mimeType: "image/png"))]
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
      // 1. streamingPreview + hostedTools rejected.
      let conflictStream = RemoteEndpoint.gemini(authentication: failAuth, transport: StubHTTPTransport())
        .interactionsModel(
          id: "gemini-3-pro",
          hostedTools: [.googleSearch()],
          configure: { $0.options = .init(functionCallArguments: .streamingPreview) },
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
        configure: { $0.options = .init(responseFormats: [.text, .image()]) },
      )
      let report = try await LanguageModelSession(model: mergedModel).respond(
        to: "Report", generating: GeminiGroundedReport.self,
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
    // Unauthorized responseFormats modality rejected before auth.
    do {
      try await LanguageModelSession(model: restricted).respond(
        to: "Draw",
        metadata: GeminiInteractionsModel.TurnControls(responseFormats: [.image()]).requestMetadata,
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
