import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing
import UniformTypeIdentifiers

@Generable
private struct GroundedSummary {
  var headline: String
}

private struct WeatherLookupTool: Tool {
  let name = "get_weather"
  let description = "Lookup weather for a city."
  @Generable struct Arguments { var city: String }
  func call(arguments: Arguments) async throws -> String { "22C in \(arguments.city)" }
}

@Suite("OpenAI Hosted Tools, Multimodal Outputs & TurnControls")
struct OpenAIHostedToolsAndMediaTests {
  private static func tinyImage(alpha: CGImageAlphaInfo = .premultipliedLast) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
      data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
      space: colorSpace, bitmapInfo: alpha.rawValue,
    )!
    return ctx.makeImage()!
  }

  private static func tinyPNGData(alpha: CGImageAlphaInfo = .premultipliedLast) -> Data {
    let image = tinyImage(alpha: alpha)
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    private static func sampleWAVData() -> Data {
      var data = Data()
      data.append(contentsOf: "RIFF".utf8)
      data.append(contentsOf: [40, 0, 0, 0])
      data.append(contentsOf: "WAVE".utf8)
      data.append(contentsOf: "fmt ".utf8)
      data.append(contentsOf: [16, 0, 0, 0, 1, 0, 1, 0, 0xC0, 0x5D, 0, 0, 0x80, 0xBB, 0, 0, 2, 0, 16, 0])
      data.append(contentsOf: "data".utf8)
      data.append(contentsOf: [4, 0, 0, 0, 1, 0, 2, 0])
      return data
    }
  #endif

  // MARK: - OpenAI Responses

  @Test(
    "An invalid image preview defers its error until completed usage has been reported",
    arguments: [
      #""partial_image_b64":"AQIDBA==","output_format":"unknown""#,
      #""partial_image_b64":"AQ!ID","output_format":"png""#,
      #""partial_image_b64":"AQID====","output_format":"png""#,
      #""partial_image_b64":"QUJ=","output_format":"png""#,
    ],
  )
  func unsupportedPreviewUsage(fields: String) async throws {
    let sse = """
      data: {"type":"response.image_generation_call.partial_image","output_index":0,"item_id":"ig",\(fields)}

      data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":7,"output_tokens":11},"output":[{"type":"image_generation_call","id":"ig","status":"completed","result":"AQIDBA==","output_format":"png"}]}}

      """
    let usage = Mutex<[Int]>([])
    let transport = StubHTTPTransport([.stream(statusCode: 201, chunks: [Data(sse.utf8)])])
    let model = RemoteEndpoint.openAI(authentication: .none, transport: transport)
      .responsesModel(id: "m", hostedTools: [.imageGeneration(.init(partialImages: 1))]) {
        $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.totalTokens) } }
      }
    await #expect {
      _ = try await LanguageModelSession(model: model).respond(to: "Draw")
    } throws: { error in
      guard case RemoteModelError.incompatibleEndpoint(201, _, _) = error else { return false }
      return true
    }
    #expect(usage.withLock { $0 } == [18])
    #expect(transport.recordedRequests.count == 1)
  }

  @Test(
    "Responses distinguishes corrupt from missing final image data even with text",
    arguments: ["\"AQ!ID\"", "\"!!!!\"", "null"],
  )
  func invalidFinalImage(result: String) async throws {
    let payload = """
      {"status":"completed","output":[
        {"type":"message","content":[{"type":"output_text","text":"Here"}]},
        {"type":"image_generation_call","status":"completed","result":\(result)}
      ],"usage":{"input_tokens":7}}
      """
    let usage = Mutex<[Int]>([])
    let transport = StubHTTPTransport([.json(statusCode: 201, body: payload)])
    let model = RemoteEndpoint.openAI(authentication: .none, transport: transport)
      .responsesModel(id: "m", hostedTools: [.imageGeneration(.init())]) {
        $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } }
      }
    await #expect {
      _ = try await LanguageModelSession(model: model).respond(to: "Draw")
    } throws: { error in
      switch error {
      case RemoteModelError.responseInterrupted: result == "null"
      case RemoteModelError.incompatibleEndpoint(201, _, _): result != "null"
      default: false
      }
    }
    #expect(usage.withLock { $0 } == [7])
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    @Test("Responses rejects unknown final image formats, falling back only for absent formats")
    func responsesImageFormat() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      func session(_ response: StubHTTPResponse) -> LanguageModelSession {
        let model = RemoteEndpoint.openAI(authentication: .none, transport: StubHTTPTransport([response]))
          .responsesModel(id: "m", hostedTools: [.imageGeneration(.init(outputFormat: .jpeg))])
        return LanguageModelSession(model: model)
      }
      let final =
        #"{"status":"completed","output":[{"type":"image_generation_call","result":"AQIDBA==","output_format":"unknown"}]}"#
      await #expect {
        _ = try await session(.json(body: final)).respond(to: "Draw")
      } throws: { error in
        guard case RemoteModelError.incompatibleEndpoint(200, _, _) = error else { return false }
        return true
      }
      let fallback =
        #"{"status":"completed","output":[{"type":"image_generation_call","result":"AQIDBA==","output_format":null}]}"#
      let result = try await session(.json(body: fallback)).respond(to: "Draw")
      #expect(
        result.transcriptEntries.contains { entry in
          if case .data(let data) = entry { return data.contentType == .jpeg }
          return false
        })
    }

    @Test(
      "Responses progressive partial images update in place, pure-media turn succeeds with usage, and explicit Attachment reuses image"
    )
    func responsesProgressivePureMediaAndExplicitReuse() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let partialB64 = Data([0x89, 0x50, 0x4E, 0x47, 0x01]).base64EncodedString()
      let finalBytes = Self.tinyPNGData()
      let finalB64 = finalBytes.base64EncodedString()

      let pureImageSSE = """
        event: response.output_item.added
        data: {"type":"response.output_item.added","output_index":0,"item":{"id":"ig_1","type":"image_generation_call","status":"in_progress"}}

        event: response.image_generation_call.partial_image
        data: {"type":"response.image_generation_call.partial_image","output_index":0,"item_id":"ig_1","partial_image_index":0,"partial_image_b64":"\(partialB64)","output_format":"png","size":"1024x1024"}

        event: response.output_item.done
        data: {"type":"response.output_item.done","output_index":0,"item":{"id":"ig_1","type":"image_generation_call","status":"completed","output_format":"png","size":"1024x1024","quality":"high","background":"transparent","revised_prompt":"A luminous crystal cat","result":"\(finalB64)"}}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":12,"output_tokens":34,"total_tokens":46},"output":[{"id":"ig_1","type":"image_generation_call","status":"completed","output_format":"png","revised_prompt":"A luminous crystal cat","result":"\(finalB64)"}]}}

        """

      let editSSE = """
        event: response.output_text.delta
        data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg_2","delta":"Edited."}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_2","status":"completed","usage":{"input_tokens":20,"output_tokens":5,"total_tokens":25},"output":[{"id":"msg_2","type":"message","role":"assistant","content":[{"type":"output_text","text":"Edited."}]}]}}

        """

      let transport = StubHTTPTransport([
        .stream(chunks: [Data(pureImageSSE.utf8)]),
        .stream(chunks: [Data(editSSE.utf8)]),
      ])
      let model = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
        id: "gpt-5.4",
        hostedTools: [
          .imageGeneration(.init(quality: .high, background: .transparent, outputFormat: .png, partialImages: 1))
        ],
        configure: { $0.options = .init(imageEncoding: .losslessPNG) },
      )

      let session = LanguageModelSession(model: model)
      let first = try await session.respond(
        to: "Draw a crystal cat",
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.imageGeneration)).requestMetadata,
      )

      // Pure-media response succeeds with empty content, accurate usage, and ONE final GeneratedImage.
      #expect(first.content == "")
      #expect(first.usage.input.totalTokenCount == 12)
      #expect(first.usage.output.totalTokenCount == 34)

      let dataEntries = first.transcriptEntries.compactMap { entry -> Transcript.DataEntry? in
        if case .data(let d) = entry { return d }
        return nil
      }
      try #require(dataEntries.count == 1)
      let image = try GeneratedImage(dataEntries[0])
      #expect(image.data == finalBytes)
      #expect(image.isPartial == false)
      #expect(image.revisedPrompt == "A luminous crystal cat")
      #expect(image.background == "transparent")
      #expect(image.source == .imageGeneration)

      // Turn 2: explicit Attachment(image) + TurnControls imageGenerationMask; Responses must NOT forge user history.
      let maskBytes = finalBytes
      let second = try await session.respond(
        metadata: OpenAIResponsesModel.TurnControls(
          toolChoice: .hostedTool(.imageGeneration),
          imageGenerationMask: .pngData(maskBytes),
        ).requestMetadata
      ) {
        "Make the background midnight blue"
        Attachment(image)
      }
      #expect(second.content == "Edited.")

      try #require(transport.recordedRequests.count == 2)
      let body1 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
      #expect(body1["tool_choice"]?["type"] == .string("image_generation"))
      #expect(body1["tools"]?[0]?["partial_images"] == .integer(1))
      #expect(body1["tools"]?[0]?["quality"] == .string("high"))

      let body2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
      let inputs2 = try #require(body2["input"]?.arrayValue)
      // Only user turn 1 + user turn 2 exist (no forged user message for assistant's generated image).
      #expect(inputs2.count == 2)
      #expect(inputs2[1]["content"]?[1]?["type"] == .string("input_image"))
      #expect(
        body2["tools"]?[0]?["input_image_mask"]?["image_url"]
          == .string("data:image/png;base64,\(maskBytes.base64EncodedString())"))
    }

    @Test("Responses web_search, code_interpreter URL-only images, file_search, auto-include, and CJK/Emoji citations")
    func responsesHostedToolsAndCitations() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let answerText = "你好🌍Swift!"
      // Unicode scalar range for "Swift": "你好"(2) + "🌍"(1) = 3 ..< 8
      let responseJSON = """
        {
          "id": "resp_tools",
          "status": "completed",
          "usage": {"input_tokens": 10, "output_tokens": 20, "total_tokens": 30},
          "output": [
            {
              "id": "ws_1",
              "type": "web_search_call",
              "status": "completed",
              "action": {
                "type": "search",
                "queries": ["Swift 6.4"],
                "sources": [{"type": "url", "url": "https://swift.org", "title": "Swift.org"}]
              }
            },
            {
              "id": "ci_1",
              "type": "code_interpreter_call",
              "status": "completed",
              "container_id": "cntr_1",
              "code": "print(42)",
              "outputs": [
                {"type": "logs", "logs": "42\\n"},
                {"type": "image", "url": "https://container.example/plot.png"}
              ]
            },
            {
              "id": "fs_1",
              "type": "file_search_call",
              "status": "completed",
              "queries": ["policy"],
              "results": [{"file_id": "file_9", "filename": "spec.pdf", "text": "Allowed", "score": 0.92}]
            },
            {
              "id": "msg_1",
              "type": "message",
              "role": "assistant",
              "content": [{
                "type": "output_text",
                "text": "\(answerText)",
                "annotations": [
                  {"type": "url_citation", "url": "https://swift.org", "title": "Swift", "start_index": 3, "end_index": 8},
                  {"type": "file_citation", "file_id": "file_9", "filename": "spec.pdf", "index": 8}
                ]
              }]
            }
          ]
        }
        """

      let transport = StubHTTPTransport([.json(statusCode: 200, body: responseJSON)])
      let model = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
        id: "gpt-5.4",
        hostedTools: [
          .webSearch(.init(allowedDomains: ["swift.org"])),
          .codeInterpreter(.init(container: .auto(memoryLimit: .fourGB))),
          .fileSearch(.init(vectorStoreIDs: ["vs_1"], includesResults: false)),
        ],
      )

      let session = LanguageModelSession(model: model, tools: [WeatherLookupTool()])
      let controls = OpenAIResponsesModel.TurnControls(
        toolChoice: .allowedTools(mode: .required, tools: [.function("get_weather"), .hostedTool(.webSearch)])
      )
      let response = try await session.respond(to: "Check Swift", metadata: controls.requestMetadata)
      #expect(response.content == answerText)

      // Verify auto-include merges web_search + code_interpreter, while honoring file_search includesResults: false.
      let sentBody = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
      let includes = try #require(sentBody["include"]?.arrayValue).compactMap(\.stringValue)
      #expect(includes == ["web_search_call.action.sources", "code_interpreter_call.outputs"])
      #expect(sentBody["tool_choice"]?["type"] == .string("allowed_tools"))
      #expect(sentBody["tool_choice"]?["mode"] == .string("required"))

      // Verify emitted DataEntries: 3 HostedToolOutputs + 1 ResponseCitations, ZERO corrupt empty GeneratedImage.
      var tools: [HostedToolOutput] = []
      var citationsList: [ResponseCitations] = []
      var images: [GeneratedImage] = []
      var responseEntryID: String?
      for entry in response.transcriptEntries {
        switch entry {
        case .response(let r): responseEntryID = r.id
        case .data(let d):
          if d.contentType == .remoteHostedToolOutput {
            tools.append(try HostedToolOutput(d))
          } else if d.contentType == .remoteResponseCitations {
            citationsList.append(try ResponseCitations(d))
          } else if d.contentType.conforms(to: .image) {
            images.append(try GeneratedImage(d))
          }
        default: break
        }
      }
      #expect(images.isEmpty)
      #expect(tools.count == 3)
      if case .codeExecution(let exec) = tools[1].kind {
        #expect(exec.logs == ["42\n"])
        #expect(exec.imageURLs == ["https://container.example/plot.png"])
      } else {
        Issue.record("Expected codeExecution HostedToolOutput")
      }
      try #require(citationsList.count == 1)
      #expect(citationsList[0].responseEntryID == responseEntryID)
      try #require(citationsList[0].citations.count == 2)
      let span = try #require(citationsList[0].citations[0].range(in: answerText))
      #expect(String(answerText[span]) == "Swift")
    }

    @Test("Responses fails fast on unauthorized TurnControls, conflicting toolCallingMode, and failed partial image")
    func responsesAuthorizationConflictsAndBarrier() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let failAuth = RemoteAuthentication.apiKey {
        Issue.record("Must fail before authentication")
        throw CancellationError()
      }
      let model = RemoteEndpoint.openAI(authentication: failAuth, transport: StubHTTPTransport()).responsesModel(
        id: "gpt-5.4",
        hostedTools: [.webSearch()],
      )
      let session = LanguageModelSession(model: model)

      // Unauthorized hosted tool rejected before auth.
      do {
        try await session.respond(
          to: "Draw",
          metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.imageGeneration)).requestMetadata,
        )
        Issue.record("Expected invalidRequest")
      } catch RemoteModelError.invalidRequest {
        // expected
      }

      // Contradictory GenerationOptions.toolCallingMode (.disallowed) vs forced hosted tool rejected before auth.
      do {
        try await session.respond(
          to: "Search",
          options: GenerationOptions(toolCallingMode: .disallowed),
          metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.webSearch)).requestMetadata,
        )
        Issue.record("Expected invalidRequest")
      } catch RemoteModelError.invalidRequest {
        // expected
      }

      // Partial image followed by failed image_generation_call crosses Committed Output Barrier (no retry) and throws.
      let failedSSE = """
        event: response.image_generation_call.partial_image
        data: {"type":"response.image_generation_call.partial_image","output_index":0,"item_id":"ig_bad","partial_image_index":0,"partial_image_b64":"\(Data([1,2,3]).base64EncodedString())","output_format":"png"}

        event: response.output_item.done
        data: {"type":"response.output_item.done","output_index":0,"item":{"id":"ig_bad","type":"image_generation_call","status":"failed","error":{"code":"server_error","message":"generation failed"}}}

        """
      let transport = StubHTTPTransport([
        .stream(chunks: [Data(failedSSE.utf8)]),
        .stream(chunks: [Data(failedSSE.utf8)]),
      ])
      let retryModel = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
        id: "gpt-5.4",
        hostedTools: [.imageGeneration(.init(partialImages: 1))],
        configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
      )
      await #expect(throws: (any Error).self) {
        try await LanguageModelSession(model: retryModel).respond(to: "Draw")
      }
      #expect(transport.recordedRequests.count == 1)

      // Structured output must NOT emit empty-text response bridge on a pure-media turn.
      let pureImgJSON = """
        {"id":"r_s","status":"completed","output":[{"id":"ig_s","type":"image_generation_call","status":"completed","output_format":"png","result":"\(Self.tinyPNGData().base64EncodedString())"}]}
        """
      let structTransport = StubHTTPTransport([.json(statusCode: 200, body: pureImgJSON)])
      let structModel = RemoteEndpoint.openAI(authentication: .none, transport: structTransport).responsesModel(
        id: "gpt-5.4",
        hostedTools: [.imageGeneration()],
      )
      await #expect(throws: GeneratedContent.ParsingError.self) {
        try await LanguageModelSession(model: structModel).respond(to: "Draw", generating: GroundedSummary.self)
      }

      // Undeclared DataOutput in ModelSupport causes FoundationModels to reject the emitted DataEntry.
      let rejectTransport = StubHTTPTransport([.json(statusCode: 200, body: pureImgJSON)])
      let noOutputModel = RemoteEndpoint.openAI(authentication: .none, transport: rejectTransport).responsesModel(
        id: "gpt-5.4",
        support: .default,
        hostedTools: [.imageGeneration()],
      )
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: noOutputModel).respond(to: "Draw")
      }

      // DynamicProfile sessions receive finalized DataEntry outputs from the adapter on OS 27.2+.
      let profileTransport = StubHTTPTransport([.json(statusCode: 200, body: pureImgJSON)])
      let profileModel = RemoteEndpoint.openAI(authentication: .none, transport: profileTransport).responsesModel(
        id: "gpt-5.4",
        hostedTools: [.imageGeneration()],
      )
      let profile = LanguageModelSession.Profile {}
        .model(profileModel)
      let profileSession = LanguageModelSession(profile: profile)
      let resp = try await profileSession.respond(to: "Draw")
      #expect(resp.content == "")
      let profileImages = resp.transcriptEntries.compactMap { entry -> GeneratedImage? in
        guard case .data(let d) = entry, d.contentType.conforms(to: .image) else { return nil }
        return try? GeneratedImage(d)
      }
      #expect(profileImages.count == 1)
    }

    // MARK: - OpenAI Chat Completions

    @Test(
      "Chat Completions streams delta.audio transcript into response, delivers GeneratedAudio, and honors audioReplay modes"
    )
    func chatAudioStreamingAndReplay() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let wav = Self.sampleWAVData()
      let half = wav.count / 2
      let chunk1B64 = Data(wav.prefix(half)).base64EncodedString()
      let chunk2B64 = Data(wav.dropFirst(half)).base64EncodedString()
      let futureEpoch = Int64(Date().timeIntervalSince1970) + 3600

      let audioSSE = """
        data: {"id":"cmpl_1","choices":[{"index":0,"delta":{"role":"assistant","audio":{"id":"audio_abc","data":"\(chunk1B64)","transcript":"Hello "}},"finish_reason":null}]}

        data: {"id":"cmpl_1","choices":[{"index":0,"delta":{"audio":{"data":"\(chunk2B64)","transcript":"world!"}},"finish_reason":null}]}

        data: {"id":"cmpl_1","choices":[{"index":0,"delta":{"audio":{"expires_at":\(futureEpoch)}},"finish_reason":"stop"}]}

        data: {"id":"cmpl_1","choices":[],"usage":{"prompt_tokens":8,"completion_tokens":15,"total_tokens":23}}

        data: [DONE]

        """

      let unaryWavJSON = """
        {
          "id": "cmpl_wav",
          "choices": [{
            "index": 0,
            "finish_reason": "stop",
            "message": {
              "role": "assistant",
              "content": null,
              "audio": {
                "id": "audio_abc",
                "expires_at": \(futureEpoch),
                "data": "\(wav.base64EncodedString())",
                "transcript": "Hello world!"
              }
            }
          }],
          "usage": {"prompt_tokens": 8, "completion_tokens": 15, "total_tokens": 23}
        }
        """

      let turn2SSE = try StubHTTPResponse.sseFixture(named: "openai-chat-basic-stream.sse")

      // 1. Default `.transcriptOnly` replays spoken text statelessly; `.wav` uses unary JSON (`stream: false`).
      let transportDefault = StubHTTPTransport([.json(statusCode: 200, body: unaryWavJSON), turn2SSE])
      let modelDefault = RemoteEndpoint.openAI(authentication: .none, transport: transportDefault).chatModel(
        id: "gpt-audio-1.5",
        configure: { $0.options = .init(audio: .init(voice: "alloy", format: .wav)) },
      )
      let sessionDefault = LanguageModelSession(model: modelDefault)
      let r1 = try await sessionDefault.respond(to: "Say hello")
      #expect(r1.content == "Hello world!")
      let dataEntry = try #require(
        r1.transcriptEntries.compactMap { entry -> Transcript.DataEntry? in
          if case .data(let d) = entry { return d }
          return nil
        }.first
      )
      let audio = try GeneratedAudio(dataEntry)
      #expect(audio.contentType == .wav)
      #expect(audio.data == wav)
      #expect(audio.transcript == "Hello world!")
      #expect(audio.audioID == "audio_abc")
      #expect(audio.voice == "alloy")

      try await sessionDefault.respond(
        to: "Follow up",
        metadata: OpenAIChatCompletionsModel.TurnControls(audio: .omit).requestMetadata,
      )
      let req1 = try TestJSON.parse(try #require(transportDefault.recordedRequests[0].body))
      #expect(req1["modalities"] == .array([.string("text"), .string("audio")]))
      #expect(req1["audio"]?["voice"] == .string("alloy"))
      // Non-PCM container audio (`.wav`) uses unary delivery (`stream: false`, no `stream_options`).
      #expect(req1["stream"] == .bool(false))
      #expect(req1["stream_options"] == nil)

      let req2 = try TestJSON.parse(try #require(transportDefault.recordedRequests[1].body))
      #expect(req2["audio"] == nil)
      #expect(req2["stream"] == .bool(true))
      #expect(req2["messages"]?[1]?["role"] == .string("assistant"))
      #expect(req2["messages"]?[1]?["content"] == .string("Hello world!"))
      #expect(req2["messages"]?[1]?["audio"] == nil)

      // 1b. A one-turn PCM override changes both streaming and decoded metadata.
      let pcmTransport = StubHTTPTransport([.stream(chunks: [Data(audioSSE.utf8)])])
      let pcmModel = RemoteEndpoint.openAI(authentication: .none, transport: pcmTransport).chatModel(
        id: "gpt-audio-1.5",
        configure: { $0.audio = .init(voice: "alloy", format: .wav) },
      )
      let pcmControls = OpenAIChatCompletionsModel.TurnControls(audio: .set(.init(voice: "nova", format: .pcm16)))
      let pcmResp = try await LanguageModelSession(model: pcmModel).respond(
        to: "Stream PCM", metadata: pcmControls.requestMetadata,
      )
      #expect(pcmResp.content == "Hello world!")
      let pcmReq = try TestJSON.parse(try #require(pcmTransport.recordedRequests[0].body))
      #expect(pcmReq["stream"] == .bool(true))
      #expect(pcmReq["stream_options"]?["include_usage"] == .bool(true))
      #expect(pcmReq["audio"]?["format"] == .string("pcm16"))
      #expect(pcmReq["audio"]?["voice"] == .string("nova"))
      let pcmEntry = try #require(
        pcmResp.transcriptEntries.compactMap { entry -> Transcript.DataEntry? in
          if case .data(let data) = entry { return data }
          return nil
        }.first)
      let pcm = try GeneratedAudio(pcmEntry)
      #expect(pcm.contentType == .remoteLinearPCM)
      #expect(pcm.voice == "nova")
      #expect(pcm.bitsPerSample == 16)

      // 2. `.serverIDWhenUnexpired` replays `audio: { id: "audio_abc" }` while unexpired.
      let transportID = StubHTTPTransport([.json(statusCode: 200, body: unaryWavJSON), turn2SSE])
      let modelID = RemoteEndpoint.openAI(authentication: .none, transport: transportID).chatModel(
        id: "gpt-audio-1.5",
        configure: {
          $0.options = .init(audio: .init(voice: "alloy", format: .wav), audioReplay: .serverIDWhenUnexpired)
        },
      )
      let sessionID = LanguageModelSession(model: modelID)
      try await sessionID.respond(to: "Say hello")
      try await sessionID.respond(to: "Follow up")
      let reqID2 = try TestJSON.parse(try #require(transportID.recordedRequests[1].body))
      #expect(reqID2["messages"]?[1]?["audio"]?["id"] == .string("audio_abc"))
    }

    @Test("Chat Completions web_search_options delivers nested url_citation annotations as ResponseCitations")
    func chatWebSearchCitations() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let unaryJSON = """
        {
          "id": "cmpl_search",
          "choices": [{
            "index": 0,
            "finish_reason": "stop",
            "message": {
              "role": "assistant",
              "content": "参考苹果官网",
              "annotations": [{
                "type": "url_citation",
                "url_citation": {
                  "url": "https://apple.com",
                  "title": "Apple",
                  "start_index": 2,
                  "end_index": 6
                }
              }]
            }
          }],
          "usage": {"prompt_tokens": 5, "completion_tokens": 7, "total_tokens": 12}
        }
        """
      let transport = StubHTTPTransport([.json(statusCode: 200, body: unaryJSON)])
      let model = RemoteEndpoint.openAI(authentication: .none, transport: transport).chatModel(
        id: "gpt-5-search-api",
        configure: {
          $0.options = .init(
            webSearch: .init(searchContextSize: .medium, userLocation: .init(country: "JP"))
          )
        },
      )
      let resp = try await LanguageModelSession(model: model).respond(to: "Apple link")
      let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
      #expect(body["web_search_options"]?["search_context_size"] == .string("medium"))
      #expect(body["web_search_options"]?["user_location"]?["approximate"]?["country"] == .string("JP"))

      let citEntry = try #require(
        resp.transcriptEntries.compactMap { entry -> Transcript.DataEntry? in
          if case .data(let d) = entry, d.contentType == .remoteResponseCitations { return d }
          return nil
        }.first
      )
      let citations = try ResponseCitations(citEntry)
      let range = try #require(citations.citations.first?.range(in: resp.content))
      #expect(String(resp.content[range]) == "苹果官网")
    }

    @Test(
      "Refusals and incomplete partial images never silently succeed, and enveloped citations work on Responses and Chat"
    )
    func refusalIncompleteAndEnvelopedCitations() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      // 1. Hosted tool output followed by refusal must throw LanguageModelError.refusal (not return "").
      let refusalAfterSearchJSON = """
        {
          "id": "resp_refuse",
          "status": "completed",
          "output": [
            {"id": "ws_1", "type": "web_search_call", "status": "completed", "action": {"type": "search", "queries": ["q"]}},
            {"id": "msg_r", "type": "message", "role": "assistant", "content": [{"type": "refusal", "refusal": "Cannot comply."}]}
          ]
        }
        """
      let refusalModel = RemoteEndpoint.openAI(
        authentication: .none, transport: StubHTTPTransport([.json(body: refusalAfterSearchJSON)]),
      ).responsesModel(
        id: "gpt-5.4",
        hostedTools: [.webSearch()],
      )
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: refusalModel).respond(to: "Restricted")
      }

      // 2. Partial image followed by response.incomplete must throw responseInterrupted.
      let incompletePartialSSE = """
        event: response.image_generation_call.partial_image
        data: {"type":"response.image_generation_call.partial_image","output_index":0,"item_id":"ig_inc","partial_image_index":0,"partial_image_b64":"\(Data([1,2,3]).base64EncodedString())","output_format":"png"}

        event: response.incomplete
        data: {"type":"response.incomplete","response":{"id":"resp_inc","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"id":"ig_inc","type":"image_generation_call","status":"generating"}]}}

        """
      let incompleteModel = RemoteEndpoint.openAI(
        authentication: .none,
        transport: StubHTTPTransport([.stream(chunks: [Data(incompletePartialSSE.utf8)])]),
      ).responsesModel(
        id: "gpt-5.4",
        hostedTools: [.imageGeneration(.init(partialImages: 1))],
      )
      await #expect(throws: RemoteModelError.self) {
        try await LanguageModelSession(model: incompleteModel).respond(to: "Draw")
      }

      // 2b. Unfinished partial image accompanied by preamble text must STILL throw responseInterrupted.
      let textPlusUnfinishedImageSSE = """
        event: response.output_text.delta
        data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg_pre","delta":"Drawing your cat..."}

        event: response.image_generation_call.partial_image
        data: {"type":"response.image_generation_call.partial_image","output_index":1,"item_id":"ig_half","partial_image_index":0,"partial_image_b64":"\(Data([1,2,3]).base64EncodedString())","output_format":"png"}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_half","status":"completed","output":[{"id":"msg_pre","type":"message","role":"assistant","content":[{"type":"output_text","text":"Drawing your cat..."}]}]}}

        """
      let halfImageModel = RemoteEndpoint.openAI(
        authentication: .none,
        transport: StubHTTPTransport([.stream(chunks: [Data(textPlusUnfinishedImageSSE.utf8)])]),
      ).responsesModel(
        id: "gpt-5.4",
        hostedTools: [.imageGeneration(.init(partialImages: 1))],
      )
      await #expect(throws: RemoteModelError.self) {
        try await LanguageModelSession(model: halfImageModel).respond(to: "Draw")
      }

      // 2c. Empty code_interpreter_call_code.done does not erase streamed code, and multi-part text shifts citations
      //     safely even when a remote offset overflows Int.max.
      let codeAndMultiPartSSE = """
        event: response.code_interpreter_call_code.delta
        data: {"type":"response.code_interpreter_call_code.delta","output_index":0,"item_id":"ci_s","delta":"print(42)"}

        event: response.code_interpreter_call_code.done
        data: {"type":"response.code_interpreter_call_code.done","output_index":0,"item_id":"ci_s","code":""}

        event: response.output_item.done
        data: {"type":"response.output_item.done","output_index":0,"item":{"id":"ci_s","type":"code_interpreter_call","status":"completed","code":"","outputs":[{"type":"logs","logs":"42\\n"}]}}

        event: response.output_item.done
        data: {"type":"response.output_item.done","output_index":1,"item":{"id":"msg_mp","type":"message","role":"assistant","content":[{"type":"output_text","text":"你好 "},{"type":"output_text","text":"Swift","annotations":[{"type":"url_citation","url":"https://swift.org","title":"Swift","start_index":0,"end_index":5},{"type":"url_citation","url":"https://overflow.example","title":"Overflow","start_index":\(Int.max),"end_index":\(Int.max)}]}]}}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_mp","status":"completed"}}

        """
      let mpModel = RemoteEndpoint.openAI(
        authentication: .none,
        transport: StubHTTPTransport([.stream(chunks: [Data(codeAndMultiPartSSE.utf8)])]),
      ).responsesModel(
        id: "gpt-5.4",
        hostedTools: [.codeInterpreter()],
      )
      let mpResp = try await LanguageModelSession(model: mpModel).respond(to: "Run")
      let mpCode = try #require(
        mpResp.transcriptEntries.compactMap { entry -> HostedToolOutput.CodeExecution? in
          guard case .data(let d) = entry, d.contentType == .remoteHostedToolOutput,
            let out = try? HostedToolOutput(d),
            case .codeExecution(let exec) = out.kind
          else { return nil }
          return exec
        }.first
      )
      #expect(mpCode.code == "print(42)")
      let mpCit = try #require(
        mpResp.transcriptEntries.compactMap { entry -> ResponseCitations? in
          guard case .data(let d) = entry, d.contentType == .remoteResponseCitations else { return nil }
          return try? ResponseCitations(d)
        }.first
      )
      let mpSpan = try #require(mpCit.citations.first?.range(in: mpResp.content))
      #expect(String(mpResp.content[mpSpan]) == "Swift")

      // 3. Unary enveloped `[String]` on Responses retains citations with suppressed offsets.
      let respEnvelopedJSON = """
        {
          "id": "resp_env",
          "status": "completed",
          "output": [{
            "id": "msg_env",
            "type": "message",
            "role": "assistant",
            "content": [{
              "type": "output_text",
              "text": "{\\"value\\":[\\"Swift\\"]}",
              "annotations": [{"type": "url_citation", "url": "https://swift.org", "title": "Swift", "start_index": 11, "end_index": 16}]
            }]
          }]
        }
        """
      let respEnvModel = RemoteEndpoint.openAI(
        authentication: .none, transport: StubHTTPTransport([.json(body: respEnvelopedJSON)]),
      ).responsesModel(
        id: "gpt-5.4",
        hostedTools: [.webSearch()],
      )
      let respEnv = try await LanguageModelSession(model: respEnvModel).respond(to: "List", generating: [String].self)
      #expect(respEnv.content == ["Swift"])
      let respCit = try #require(
        respEnv.transcriptEntries.compactMap { entry -> ResponseCitations? in
          guard case .data(let d) = entry, d.contentType == .remoteResponseCitations else { return nil }
          return try? ResponseCitations(d)
        }.first
      )
      #expect(respCit.citations.count == 1)
      #expect(respCit.citations[0].utf8Range == nil)

      // 4. Enveloped `[String]` on Chat Completions also suppresses shifted offsets.
      let chatEnvelopedJSON = """
        {
          "id": "cmpl_env",
          "choices": [{
            "index": 0,
            "finish_reason": "stop",
            "message": {
              "role": "assistant",
              "content": "{\\"value\\":[\\"Apple\\"]}",
              "annotations": [{"type": "url_citation", "url_citation": {"url": "https://apple.com", "title": "Apple", "start_index": 11, "end_index": 16}}]
            }
          }]
        }
        """
      let chatEnvModel = RemoteEndpoint.openAI(
        authentication: .none, transport: StubHTTPTransport([.json(body: chatEnvelopedJSON)]),
      ).chatModel(
        id: "gpt-5-search-api"
      )
      let chatEnv = try await LanguageModelSession(model: chatEnvModel).respond(to: "List", generating: [String].self)
      #expect(chatEnv.content == ["Apple"])
      let chatCit = try #require(
        chatEnv.transcriptEntries.compactMap { entry -> ResponseCitations? in
          guard case .data(let d) = entry, d.contentType == .remoteResponseCitations else { return nil }
          return try? ResponseCitations(d)
        }.first
      )
      #expect(chatCit.citations.count == 1)
      #expect(chatCit.citations[0].utf8Range == nil)
    }
  #endif

  @Test(
    "Chat distinguishes truncated audio from corrupt data despite a valid prefix and transcript",
    arguments: [
      ("stop", "B"), ("stop", "AQ!ID"), ("stop", "AA=A"), ("stop", "AQ="), ("stop", "QUJ"), ("stop", "QR"),
      ("length", "B"), ("length", "AQID"), ("incomplete", "QUJ"),
    ],
  )
  func invalidChatAudio(reason: String, tail: String) async throws {
    let sse = """
      data: {"choices":[{"delta":{"audio":{"data":"AQID","transcript":"Hello"}}}]}

      data: {"choices":[{"delta":{"audio":{"data":"\(tail)"}},"finish_reason":"\(reason)"}],"usage":{"prompt_tokens":7}}

      data: [DONE]

      """
    let usage = Mutex<[Int]>([])
    let transport = StubHTTPTransport([.stream(chunks: [Data(sse.utf8)])])
    let model = RemoteEndpoint.openAI(authentication: .none, transport: transport).chatModel(id: "m") {
      $0.audio = .init(voice: "alloy", format: .pcm16)
      $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } }
    }
    await #expect {
      _ = try await LanguageModelSession(model: model).respond(to: "Speak")
    } throws: { error in
      switch error {
      case RemoteModelError.responseInterrupted: reason != "stop"
      case RemoteModelError.incompatibleEndpoint(200, _, _): reason == "stop"
      default: false
      }
    }
    #expect(usage.withLock { $0 } == [7])
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    @Test("Chat unaligned streaming Base64 audio and expired/cross-origin audioReplay fallback work cleanly")
    func chatUnalignedBase64AndExpiredAudioReplay() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      // Split independently padded Base64 frames awkwardly across 1-char / 3-char boundaries + unpadded tail.
      let frame1 = Data("RIFF".utf8).base64EncodedString()  // "UklGRg==" (Wait: 4 bytes -> "UklGRg==")
      let frame2 = Data([0x01, 0x02]).base64EncodedString()  // "AQI="
      let combinedSplit1 = String(frame1.prefix(5))  // "UklGR"
      let combinedSplit2 = String(frame1.dropFirst(5)) + String(frame2.prefix(2))  // "g==AQ"
      let combinedSplit3 = String(frame2.dropFirst(2).dropLast())  // "I" (unpadded tail!)
      let pastEpoch: Int64 = 1_000_000

      let splitSSE = """
        data: {"id":"cmpl_b64","choices":[{"index":0,"delta":{"role":"assistant","audio":{"id":"audio_exp","data":"\(combinedSplit1)","transcript":"Expired"}},"finish_reason":null}]}

        data: {"id":"cmpl_b64","choices":[{"index":0,"delta":{"audio":{"data":"\(combinedSplit2)"}},"finish_reason":null}]}

        data: {"id":"cmpl_b64","choices":[{"index":0,"delta":{"audio":{"data":"\(combinedSplit3)","expires_at":\(pastEpoch)}},"finish_reason":"stop"}]}

        data: [DONE]

        """

      let turn2SSE = try StubHTTPResponse.sseFixture(named: "openai-chat-basic-stream.sse")
      let transport = StubHTTPTransport([.stream(chunks: [Data(splitSSE.utf8)]), turn2SSE, turn2SSE])
      let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
      let model = endpoint.chatModel(
        id: "gpt-audio-1.5",
        configure: {
          $0.options = .init(audio: .init(voice: "alloy", format: .wav), audioReplay: .serverIDWhenUnexpired)
        },
      )
      let session = LanguageModelSession(model: model)
      let r1 = try await session.respond(to: "Speak")
      let audioEntry = try #require(
        r1.transcriptEntries.compactMap { entry -> GeneratedAudio? in
          guard case .data(let d) = entry, d.contentType == .wav else { return nil }
          return try? GeneratedAudio(d)
        }.first
      )
      #expect(audioEntry.data == Data("RIFF".utf8) + Data([0x01, 0x02]))

      // Expired audio ID must fall back to transcript text rather than sending `audio: { id }`.
      try await session.respond(to: "Next")
      let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
      #expect(req2["messages"]?[1]?["audio"] == nil)
      #expect(req2["messages"]?[1]?["content"] == .string("Expired"))

      // Cross-origin transcript must also never replay `audio: { id }` even if unexpired.
      let otherModel = endpoint.chatModel(
        id: "gpt-audio-other",
        configure: { $0.options = .init(audioReplay: .serverIDWhenUnexpired) },
      )
      try await LanguageModelSession(model: otherModel, transcript: session.transcript).respond(to: "Next")
      let req3 = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
      #expect(req3["messages"]?[1]?["audio"] == nil)
    }
  #endif

  @Test("Chat resolves audio and search independently, replacing whole values for just one turn")
  func chatOptionOverrides() async throws {
    typealias Chat = OpenAIChatCompletionsModel
    let ok = StubHTTPResponse.json(body: #"{"choices":[{"message":{"content":"OK"},"finish_reason":"stop"}]}"#)
    let transport = StubHTTPTransport(Array(repeating: ok, count: 4))
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let model = endpoint.chatModel(id: "m") {
      $0.audio = .init(voice: "alloy", format: .mp3)
      $0.webSearch = .init(searchContextSize: .high, userLocation: .init(city: "Tokyo"))
    }
    let session = LanguageModelSession(model: model)
    let search = Chat.TurnControls(audio: .omit, webSearch: .set(.init(searchContextSize: .low)))
    try await session.respond(to: "Search", metadata: search.requestMetadata)
    let speak = Chat.TurnControls(audio: .set(.init(voice: "nova")), webSearch: .omit)
    try await session.respond(to: "Speak", metadata: speak.requestMetadata)
    try await session.respond(to: "Defaults", metadata: Chat.TurnControls().requestMetadata)
    let enable = Chat.TurnControls(audio: .set(.init(voice: "echo")), webSearch: .set(.init()))
    try await LanguageModelSession(model: endpoint.compatibleChatModel(id: "m")).respond(
      to: "Enable", metadata: enable.requestMetadata,
    )

    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 4)
    #expect(bodies[0]["audio"] == nil)
    #expect(bodies[0]["modalities"] == nil)
    #expect(bodies[0]["stream"] == .bool(true))
    #expect(bodies[0]["web_search_options"] == .object(["search_context_size": .string("low")]))
    #expect(bodies[1]["audio"] == .object(["voice": .string("nova"), "format": .string("wav")]))
    #expect(bodies[1]["web_search_options"] == nil)
    #expect(bodies[2]["audio"]?["format"] == .string("mp3"))
    #expect(bodies[2]["web_search_options"]?["user_location"]?["approximate"]?["city"] == .string("Tokyo"))
    #expect(bodies[3]["stream"] == .bool(false))
    #expect(bodies[3]["audio"]?["voice"] == .string("echo"))
    #expect(bodies[3]["web_search_options"] == .object([:]))
  }

  @Test("Native required mode accepts hosted-only turns after narrowing the tool list")
  func requiredHostedTools() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
      try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let responses = RemoteEndpoint.openAI(authentication: .none, transport: transport)
      .responsesModel(id: "m", hostedTools: [.imageGeneration(), .webSearch()])
    let gemini = RemoteEndpoint.gemini(authentication: .none, transport: transport)
      .interactionsModel(id: "m", hostedTools: [.googleSearch(), .urlContext])
    let required = GenerationOptions(toolCallingMode: .required)
    try await LanguageModelSession(model: responses).respond(
      to: "Search", options: required,
      metadata: OpenAIResponsesModel.TurnControls(disabledHostedTools: [.imageGeneration]).requestMetadata,
    )
    try await LanguageModelSession(model: gemini).respond(
      to: "Search", options: required,
      metadata: GeminiInteractionsModel.TurnControls(disabledHostedTools: [.urlContext]).requestMetadata,
    )
    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 2)
    #expect(bodies[0]["tool_choice"] == .string("required"))
    #expect(bodies[0]["tools"]?[0]?["type"] == .string("web_search"))
    #expect(bodies[1]["generation_config"]?["tool_choice"] == .string("any"))
    #expect(bodies[1]["tools"]?[0]?["type"] == .string("google_search"))
  }

  @Test("Invalid or excluded Responses editing masks fail before credential lookup")
  func invalidImageMasks() async throws {
    typealias Controls = OpenAIResponsesModel.TurnControls
    let transport = StubHTTPTransport()
    let model = RemoteEndpoint.openAI(
      authentication: .apiKey {
        Issue.record("An invalid or excluded mask must fail before authentication")
        throw CancellationError()
      },
      transport: transport,
    ).responsesModel(id: "m", hostedTools: [.imageGeneration(), .webSearch()]) {
      $0.imageEncoding = .losslessPNG
    }
    let choices: [Controls.ToolChoice] = [
      .hostedTool(.webSearch), .function("get_weather"),
      .allowedTools(mode: .auto, tools: [.hostedTool(.webSearch), .function("get_weather")]),
    ]
    let excluded = choices.map { Controls(toolChoice: $0, imageGenerationMask: .fileID("mask")) }
    let invalid: [Controls.ImageMask] = [
      .fileID(" \n"), .pngData(Data()), .pngData(Data([0xFF, 0xD8, 0xFF])),
      .pngData(Self.tinyPNGData(alpha: .noneSkipLast)),
    ]
    let input = Self.tinyImage()
    for controls in excluded + invalid.map({ Controls(imageGenerationMask: $0) }) {
      await #expect {
        _ = try await LanguageModelSession(model: model, tools: [WeatherLookupTool()]).respond(
          metadata: controls.requestMetadata
        ) {
          "Edit"
          Attachment(input)
        }
      } throws: { error in
        guard case RemoteModelError.invalidRequest = error else { return false }
        return true
      }
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Inline masks must match the first input after image encoding")
  func maskMatchesEncodedImage() async throws {
    let endpoint = RemoteEndpoint.openAI(
      authentication: .apiKey {
        Issue.record("A mismatched mask must fail before authentication")
        throw CancellationError()
      },
      transport: StubHTTPTransport(),
    )
    let input = Self.tinyImage()
    let mask = OpenAIResponsesModel.TurnControls(imageGenerationMask: .pngData(Self.tinyPNGData()))
    let cases: [(ImageEncoding, OpenAIResponsesModel.HostedTool.ImageGeneration.Action, Bool)] = [
      (.default, .edit, true), (.init(format: .png, maxLongEdge: 1), .edit, true),
      (.losslessPNG, .generate, true), (.losslessPNG, .auto, false),
    ]
    for (encoding, action, attachInput) in cases {
      let model = endpoint.responsesModel(id: "m", hostedTools: [.imageGeneration(.init(action: action))]) {
        $0.imageEncoding = encoding
      }
      await #expect {
        _ = try await LanguageModelSession(model: model).respond(metadata: mask.requestMetadata) {
          "Edit"
          if attachInput { Attachment(input) }
        }
      } throws: { error in
        guard case RemoteModelError.invalidRequest = error else { return false }
        return true
      }
    }
  }

  @Test("Unrequested Chat audio is not labeled with a default voice or format")
  func unrequestedChatAudio() async throws {
    let payload =
      #"{"choices":[{"message":{"audio":{"data":"AQIDBA==","transcript":"audio"}},"finish_reason":"stop"}],"usage":{"prompt_tokens":7}}"#
    let sse = """
      data: {"choices":[{"delta":{"audio":{"data":"AQIDBA==","transcript":"audio"}},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.json(statusCode: 201, body: payload), .stream(chunks: [Data(sse.utf8)])])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let usage = Mutex<[Int]>([])
    let configured = endpoint.chatModel(id: "m") {
      $0.audio = .init(voice: "alloy", format: .mp3)
      $0.tokenUsageObserver = { value in usage.withLock { $0.append(value.inputTokens) } }
    }
    let omit = OpenAIChatCompletionsModel.TurnControls(audio: .omit)
    await #expect {
      _ = try await LanguageModelSession(model: configured).respond(to: "Text", metadata: omit.requestMetadata)
    } throws: { error in
      guard case RemoteModelError.incompatibleEndpoint(201, _, _) = error else { return false }
      return true
    }
    #expect(usage.withLock { $0 } == [7])
    await #expect {
      _ = try await LanguageModelSession(model: endpoint.chatModel(id: "m")).respond(to: "Text")
    } throws: { error in
      guard case RemoteModelError.incompatibleEndpoint(200, _, _) = error else { return false }
      return true
    }
  }

  @Test("OpenAI Responses and Chat TurnControls validate conflicts and encode function/allowedTools on OS 27.0+")
  func openAITurnControlsOS270Coverage() async throws {
    let failAuth = RemoteAuthentication.apiKey {
      Issue.record("Invalid TurnControls must fail before authentication")
      throw CancellationError()
    }
    // Responses: disabling all authorized hosted tools contradicts explicit `.required`.
    let respModel = RemoteEndpoint.openAI(authentication: failAuth, transport: StubHTTPTransport()).responsesModel(
      id: "gpt-5.4",
      hostedTools: [.webSearch()],
    )
    do {
      try await LanguageModelSession(model: respModel).respond(
        to: "Search",
        options: GenerationOptions(toolCallingMode: .required),
        metadata: OpenAIResponsesModel.TurnControls(disabledHostedTools: [.webSearch]).requestMetadata,
      )
      Issue.record("Expected invalidRequest")
    } catch RemoteModelError.invalidRequest {
      // expected
    }

    // Chat: TurnControls encodes `.function` and `.allowedTools` and rejects unknown functions before auth.
    let chatTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-basic-stream.sse"),
      try .sseFixture(named: "openai-chat-basic-stream.sse"),
    ])
    let chatModel = RemoteEndpoint.openAI(authentication: .none, transport: chatTransport).chatModel(
      id: "gpt-4.1"
    )
    let chatSession = LanguageModelSession(model: chatModel, tools: [WeatherLookupTool()])
    try await chatSession.respond(
      to: "Weather",
      metadata: OpenAIChatCompletionsModel.TurnControls(toolChoice: .function("get_weather")).requestMetadata,
    )
    try await chatSession.respond(
      to: "Weather 2",
      metadata: OpenAIChatCompletionsModel.TurnControls(
        toolChoice: .allowedTools(mode: .auto, functions: ["get_weather"])
      ).requestMetadata,
    )
    let req1 = try TestJSON.parse(try #require(chatTransport.recordedRequests[0].body))
    #expect(req1["tool_choice"]?["function"]?["name"] == .string("get_weather"))
    let req2 = try TestJSON.parse(try #require(chatTransport.recordedRequests[1].body))
    #expect(req2["tool_choice"]?["type"] == .string("allowed_tools"))
    #expect(req2["tool_choice"]?["allowed_tools"]?["mode"] == .string("auto"))

    let chatFail = RemoteEndpoint.openAI(authentication: failAuth, transport: StubHTTPTransport()).chatModel(
      id: "gpt-4.1"
    )
    do {
      try await LanguageModelSession(model: chatFail, tools: [WeatherLookupTool()]).respond(
        to: "Bad",
        metadata: OpenAIChatCompletionsModel.TurnControls(toolChoice: .function("unknown")).requestMetadata,
      )
      Issue.record("Expected invalidRequest")
    } catch RemoteModelError.invalidRequest {
      // expected
    }
    do {
      try await LanguageModelSession(model: chatFail).respond(
        to: "Corrupt",
        metadata: ["rfm.openai.chat.turn_controls": "not-json"],
      )
      Issue.record("Expected invalidRequest for corrupted Chat TurnControls")
    } catch RemoteModelError.invalidRequest {
      // expected
    }
    do {
      try await LanguageModelSession(model: respModel).respond(
        to: "Corrupt",
        metadata: ["rfm.openai.responses.turn_controls": "not-json"],
      )
      Issue.record("Expected invalidRequest for corrupted Responses TurnControls")
    } catch RemoteModelError.invalidRequest {
      // expected
    }

    // Response validation rejects local function calls excluded by TurnControls before Tool.call runs.
    let forbiddenResponsesJSON = """
      {"id":"r_forbid","status":"completed","output":[{"id":"fc_1","type":"function_call","call_id":"call_1","name":"get_weather","arguments":"{\\"city\\":\\"Tokyo\\"}"}]}
      """
    let forbidRespModel = RemoteEndpoint.openAI(
      authentication: .none, transport: StubHTTPTransport([.json(body: forbiddenResponsesJSON)]),
    ).responsesModel(
      id: "gpt-5.4",
      hostedTools: [.webSearch()],
    )
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await LanguageModelSession(model: forbidRespModel, tools: [WeatherLookupTool()]).respond(
        to: "Only search",
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.webSearch)).requestMetadata,
      )
    }

    let forbiddenChatJSON = """
      {"id":"c_forbid","choices":[{"index":0,"finish_reason":"tool_calls","message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"get_weather","arguments":"{\\"city\\":\\"Tokyo\\"}"}}]}}]}
      """
    let forbidChatModel = RemoteEndpoint.openAI(
      authentication: .none, transport: StubHTTPTransport([.json(body: forbiddenChatJSON)]),
    ).chatModel(
      id: "gpt-4.1"
    )
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await LanguageModelSession(model: forbidChatModel, tools: [WeatherLookupTool()]).respond(
        to: "No tools",
        metadata: OpenAIChatCompletionsModel.TurnControls(toolChoice: .disallowed).requestMetadata,
      )
    }
  }

  @Test(
    "Responses hosted shell encodes container_auto/container_reference, pairs shell_call + shell_call_output, and streams events"
  )
  func responsesHostedShellEncodingAndDecoding() async throws {
    // 1. Unary paired shell_call + shell_call_output (no `id` on output) + container_file_citation.
    let answerText = "Report saved to /mnt/data/report.csv"
    let unaryShellJSON = """
      {
        "id": "resp_shell_1",
        "status": "completed",
        "usage": {"input_tokens": 14, "output_tokens": 22, "total_tokens": 36},
        "output": [
          {
            "id": "sh_1",
            "type": "shell_call",
            "call_id": "call_sh_1",
            "status": "completed",
            "environment": {"type": "container_reference", "container_id": "cntr_auto_42"},
            "action": {
              "commands": ["python3 analyze.py", "sleep 999"],
              "timeout_ms": 30000,
              "max_output_length": 4096
            }
          },
          {
            "type": "shell_call_output",
            "call_id": "call_sh_1",
            "status": "completed",
            "error": null,
            "max_output_length": 4096,
            "output": [
              {"stdout": "ok\\n", "stderr": "", "outcome": {"type": "exit", "exit_code": 0}},
              {"stdout": "", "stderr": "timed out", "outcome": {"type": "timeout"}}
            ]
          },
          {
            "id": "msg_sh_1",
            "type": "message",
            "role": "assistant",
            "content": [{
              "type": "output_text",
              "text": "\(answerText)",
              "annotations": [{
                "type": "container_file_citation",
                "container_id": "cntr_auto_42",
                "file_id": "cfile_1",
                "filename": "report.csv",
                "start_index": 16,
                "end_index": 36
              }]
            }]
          }
        ]
      }
      """

    // 2. Streaming SSE exercising shell_call_command.* + shell_call_output_content.* with matching call_id and no `id`,
    //    plus an unpaired failed shell_call_output.
    let streamingShellSSE = """
      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"shell_call","call_id":"call_sh_2","status":"in_progress","environment":{"type":"container_reference","container_id":"cntr_auto_42"}}}

      event: response.shell_call_command.added
      data: {"type":"response.shell_call_command.added","output_index":0,"command_index":0,"command":""}

      event: response.shell_call_command.delta
      data: {"type":"response.shell_call_command.delta","output_index":0,"command_index":0,"delta":"uname "}

      event: response.shell_call_command.delta
      data: {"type":"response.shell_call_command.delta","output_index":0,"command_index":0,"delta":"-a"}

      event: response.shell_call_command.done
      data: {"type":"response.shell_call_command.done","output_index":0,"command_index":0,"command":""}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":0,"item":{"type":"shell_call","call_id":"call_sh_2","status":"completed","action":{"commands":[]}}}

      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":1,"item":{"type":"shell_call_output","call_id":"call_sh_2","status":"in_progress"}}

      event: response.shell_call_output_content.delta
      data: {"type":"response.shell_call_output_content.delta","output_index":1,"item_id":"sho_2","command_index":0,"delta":{"stdout":"Linux ","stderr":""}}

      event: response.shell_call_output_content.delta
      data: {"type":"response.shell_call_output_content.delta","output_index":1,"item_id":"sho_2","command_index":0,"delta":{"stdout":"6.1\\n","stderr":"warn\\n"}}

      event: response.shell_call_output_content.done
      data: {"type":"response.shell_call_output_content.done","output_index":1,"item_id":"sho_2","command_index":0,"output":[{"stdout":"","stderr":"","outcome":{"type":"exit","exit_code":0}}]}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":1,"item":{"type":"shell_call_output","call_id":"call_sh_2","status":"completed","output":[]}}

      event: response.output_item.done
      data: {"type":"response.output_item.done","output_index":2,"item":{"id":"sho_orphan","type":"shell_call_output","call_id":"call_orphan","status":"failed","error":{"message":"sandbox error"},"output":[{"stdout":"","stderr":"boom","outcome":{"type":"exit","exit_code":1}}]}}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":3,"item_id":"msg_sh_2","delta":"Linux 6.1"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_shell_2","status":"completed","usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16},"output":[{"type":"shell_call","call_id":"call_sh_2","status":"completed","environment":{"type":"container_reference","container_id":"cntr_auto_42"},"action":{"commands":[]}},{"type":"shell_call_output","call_id":"call_sh_2","status":"completed","output":[]},{"id":"sho_orphan","type":"shell_call_output","call_id":"call_orphan","status":"failed","error":{"message":"sandbox error"},"output":[{"stdout":"","stderr":"boom","outcome":{"type":"exit","exit_code":1}}]},{"id":"msg_sh_2","type":"message","role":"assistant","content":[{"type":"output_text","text":"Linux 6.1"}]}]}}

      """

    let transport = StubHTTPTransport([
      .json(statusCode: 200, body: unaryShellJSON),
      .stream(chunks: [Data(streamingShellSSE.utf8)]),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])

    let autoModel = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [
        .shell(
          .init(
            environment: .auto(
              fileIDs: ["file_csv"],
              memoryLimit: .fourGB,
              networkPolicy: .allowlist(allowedDomains: ["pypi.org", "github.com"]),
              skills: [
                .reference(skillID: "skill_1"),
                .reference(skillID: "openai-spreadsheets", version: "latest"),
              ],
            )
          )
        )
      ],
      configure: { $0.options = .init(maxToolCalls: 4) },
    )

    let first = try await LanguageModelSession(model: autoModel).respond(
      to: "Analyze CSV",
      metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.shell)).requestMetadata,
    )
    #expect(first.content == answerText)

    let req1 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(req1["max_tool_calls"] == .integer(4))
    #expect(req1["include"] == nil)
    #expect(req1["tool_choice"]?["type"] == .string("shell"))
    let shellTool1 = try #require(req1["tools"]?[0])
    #expect(shellTool1["type"] == .string("shell"))
    #expect(shellTool1["environment"]?["type"] == .string("container_auto"))
    #expect(shellTool1["environment"]?["file_ids"] == .array([.string("file_csv")]))
    #expect(shellTool1["environment"]?["memory_limit"] == .string("4g"))
    #expect(shellTool1["environment"]?["network_policy"]?["type"] == .string("allowlist"))
    #expect(
      shellTool1["environment"]?["network_policy"]?["allowed_domains"]
        == .array([.string("pypi.org"), .string("github.com")]))
    #expect(shellTool1["environment"]?["skills"]?[0]?["type"] == .string("skill_reference"))
    #expect(shellTool1["environment"]?["skills"]?[0]?["skill_id"] == .string("skill_1"))
    #expect(shellTool1["environment"]?["skills"]?[0]?["version"] == nil)
    #expect(shellTool1["environment"]?["skills"]?[1]?["version"] == .string("latest"))

    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        let firstToolOutputs = try first.transcriptEntries.compactMap { entry -> HostedToolOutput? in
          guard case .data(let d) = entry, d.contentType == .remoteHostedToolOutput else { return nil }
          return try HostedToolOutput(d)
        }
        try #require(firstToolOutputs.count == 1)
        #expect(firstToolOutputs[0].id.hasSuffix("_hosted_0"))
        #expect(firstToolOutputs[0].callID == "call_sh_1")
        #expect(firstToolOutputs[0].status == "completed")
        #expect(firstToolOutputs[0].isError == false)
        guard case .shell(let shell1) = firstToolOutputs[0].kind else {
          Issue.record("Expected HostedToolOutput.Kind.shell")
          return
        }
        #expect(shell1.commands == ["python3 analyze.py", "sleep 999"])
        #expect(shell1.containerID == "cntr_auto_42")
        #expect(shell1.timeoutMs == 30_000)
        #expect(shell1.maxOutputLength == 4096)
        #expect(
          shell1.outputs
            == [
              .init(stdout: "ok\n", stderr: "", outcome: .exit(0)),
              .init(stdout: "", stderr: "timed out", outcome: .timeout),
            ])

        let citations1 = try #require(
          first.transcriptEntries.compactMap { entry -> ResponseCitations? in
            guard case .data(let d) = entry, d.contentType == .remoteResponseCitations else { return nil }
            return try ResponseCitations(d)
          }.first
        )
        try #require(citations1.citations.count == 1)
        #expect(
          citations1.citations[0].kind
            == .containerFile(containerID: "cntr_auto_42", fileID: "cfile_1", filename: "report.csv"))
        let citRange = try #require(citations1.citations[0].range(in: answerText))
        #expect(String(answerText[citRange]) == "/mnt/data/report.csv")
      }
    #endif

    // Reuse existing container via container_reference and stream shell events.
    let reuseModel = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [.shell(.init(environment: .existing("cntr_auto_42")))],
    )
    let second = try await LanguageModelSession(model: reuseModel).respond(
      to: "Check kernel",
      metadata: OpenAIResponsesModel.TurnControls(
        toolChoice: .allowedTools(mode: .auto, tools: [.hostedTool(.shell)])
      ).requestMetadata,
    )
    #expect(second.content == "Linux 6.1")

    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(req2["tools"]?[0]?["environment"]?["type"] == .string("container_reference"))
    #expect(req2["tools"]?[0]?["environment"]?["container_id"] == .string("cntr_auto_42"))
    #expect(req2["tool_choice"]?["type"] == .string("allowed_tools"))
    #expect(req2["tool_choice"]?["tools"]?[0]?["type"] == .string("shell"))

    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        let secondToolOutputs = try second.transcriptEntries.compactMap { entry -> HostedToolOutput? in
          guard case .data(let d) = entry, d.contentType == .remoteHostedToolOutput else { return nil }
          return try HostedToolOutput(d)
        }
        try #require(secondToolOutputs.count == 2)
        #expect(secondToolOutputs[0].callID == "call_sh_2")
        #expect(secondToolOutputs[0].isError == false)
        if case .shell(let streamed) = secondToolOutputs[0].kind {
          #expect(streamed.commands == ["uname -a"])
          #expect(streamed.containerID == "cntr_auto_42")
          #expect(streamed.outputs == [.init(stdout: "Linux 6.1\n", stderr: "warn\n", outcome: .exit(0))])
        } else {
          Issue.record("Expected paired streamed shell output")
        }
        #expect(secondToolOutputs[1].callID == "call_orphan")
        #expect(secondToolOutputs[1].status == "failed")
        #expect(secondToolOutputs[1].isError == true)
        if case .shell(let orphan) = secondToolOutputs[1].kind {
          #expect(orphan.commands.isEmpty)
          #expect(orphan.outputs == [.init(stdout: "", stderr: "boom", outcome: .exit(1))])
        } else {
          Issue.record("Expected unpaired shell_call_output fallback")
        }
      }
    #endif

    // Disabling `.shell` via TurnControls omits tools completely when no other tools are active.
    try await LanguageModelSession(model: reuseModel).respond(
      to: "Plain answer",
      metadata: OpenAIResponsesModel.TurnControls(disabledHostedTools: [.shell]).requestMetadata,
    )
    let req3 = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    #expect(req3["tools"] == nil)
  }

  @Test(
    "Responses file_search filters/ranking/attributes, web_search image_settings/results/budget, and code_interpreter network_policy"
  )
  func responsesFineGrainedHostedToolParameters() async throws {
    let combinedJSON = """
      {
        "id": "resp_fine",
        "status": "completed",
        "usage": {"input_tokens": 11, "output_tokens": 13, "total_tokens": 24},
        "output": [
          {
            "id": "ws_img",
            "type": "web_search_call",
            "status": "completed",
            "action": {
              "type": "search",
              "queries": ["Golden Gate Bridge sunset"],
              "sources": [{"type": "url", "url": "https://example.com/bridge", "title": "Bridge"}]
            },
            "results": [
              {
                "type": "image_result",
                "image_url": "https://cdn.example/bridge.jpg",
                "source_website_url": "https://example.com/bridge",
                "thumbnail_url": "https://cdn.example/bridge-thumb.jpg",
                "caption": "Golden Gate Bridge at sunset",
                "image_width": 2400,
                "image_height": 1600,
                "thumbnail_width": 640,
                "thumbnail_height": 427
              },
              {
                "type": "image_result",
                "image_url": "https://cdn.example/bridge-2.jpg",
                "source_website_url": "https://example.com/bridge-2",
                "thumbnail_url": null,
                "caption": null
              },
              {
                "type": "text_result",
                "url": "https://example.com/bridge",
                "title": "Bridge Guide",
                "snippet": "Sunset viewpoints"
              }
            ]
          },
          {
            "id": "fs_attr",
            "type": "file_search_call",
            "status": "completed",
            "queries": ["deep research"],
            "results": [
              {
                "file_id": "file_blog",
                "filename": "deep_research.pdf",
                "text": "Research overview",
                "score": 0.91,
                "attributes": {
                  "category": "blog",
                  "published_ts": 1704067200,
                  "weight": 1.25,
                  "featured": true,
                  "ignored_null": null
                }
              }
            ]
          },
          {
            "id": "msg_fine",
            "type": "message",
            "role": "assistant",
            "content": [{"type": "output_text", "text": "Found results."}]
          }
        ]
      }
      """

    let transport = StubHTTPTransport([
      .json(statusCode: 200, body: combinedJSON),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])

    let filter: OpenAIResponsesModel.HostedTool.FileSearch.Filter = .or([
      .and([
        .in(key: "category", values: [.string("blog"), .string("announcement")]),
        .greaterThanOrEqual(key: "published_ts", value: .integer(1_704_067_200)),
        .lessThan(key: "published_ts", value: .integer(1_710_892_800)),
        .notIn(key: "status", values: [.string("draft")]),
      ]),
      .and([
        .equals(key: "featured", value: .bool(true)),
        .notEquals(key: "weight", value: .double(0.5)),
        .greaterThan(key: "rank", value: .integer(1)),
        .lessThanOrEqual(key: "rank", value: .integer(10)),
      ]),
    ])

    let model = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [
        .webSearch(
          .init(
            userLocation: .init(city: "Tokyo", country: "JP", region: "Tokyo", timezone: "Asia/Tokyo"),
            searchContentTypes: [.image, .text],
            imageSettings: .init(maxResults: 3, caption: true),
            returnTokenBudget: .unlimited,
          )
        ),
        .fileSearch(
          .init(
            vectorStoreIDs: ["vs_main"],
            maxNumResults: 5,
            filters: filter,
            rankingOptions: .init(
              ranker: .default20241115,
              scoreThreshold: 0.45,
              hybridSearch: .init(embeddingWeight: 0.7, textWeight: 0.3),
            ),
          )
        ),
        .codeInterpreter(
          .init(
            container: .auto(
              fileIDs: ["file_data"],
              memoryLimit: .sixteenGB,
              networkPolicy: .disabled,
            )
          )
        ),
      ],
    )

    let response = try await LanguageModelSession(model: model).respond(to: "Search everything")
    #expect(response.content == "Found results.")

    let body = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let includes = try #require(body["include"]?.arrayValue).compactMap(\.stringValue)
    #expect(
      includes
        == [
          "web_search_call.action.sources",
          "web_search_call.results",
          "file_search_call.results",
          "code_interpreter_call.outputs",
        ])

    // Verify web_search wire fields (including flat Responses user_location shape).
    let wsTool = try #require(body["tools"]?[0])
    #expect(wsTool["user_location"]?["type"] == .string("approximate"))
    #expect(wsTool["user_location"]?["city"] == .string("Tokyo"))
    #expect(wsTool["user_location"]?["country"] == .string("JP"))
    #expect(wsTool["user_location"]?["region"] == .string("Tokyo"))
    #expect(wsTool["user_location"]?["timezone"] == .string("Asia/Tokyo"))
    #expect(wsTool["user_location"]?["approximate"] == nil)
    #expect(wsTool["search_content_types"] == .array([.string("image"), .string("text")]))
    #expect(wsTool["image_settings"]?["max_results"] == .integer(3))
    #expect(wsTool["image_settings"]?["caption"] == .bool(true))
    #expect(wsTool["return_token_budget"] == .string("unlimited"))

    // Verify file_search filters + ranking_options wire fields.
    let fsTool = try #require(body["tools"]?[1])
    #expect(fsTool["filters"]?["type"] == .string("or"))
    #expect(fsTool["filters"]?["filters"]?[0]?["type"] == .string("and"))
    #expect(fsTool["filters"]?["filters"]?[0]?["filters"]?[0]?["type"] == .string("in"))
    #expect(
      fsTool["filters"]?["filters"]?[0]?["filters"]?[0]?["value"]
        == .array([.string("blog"), .string("announcement")]))
    #expect(fsTool["filters"]?["filters"]?[0]?["filters"]?[1]?["type"] == .string("gte"))
    #expect(fsTool["filters"]?["filters"]?[0]?["filters"]?[1]?["value"] == .integer(1_704_067_200))
    #expect(fsTool["filters"]?["filters"]?[0]?["filters"]?[2]?["type"] == .string("lt"))
    #expect(fsTool["filters"]?["filters"]?[0]?["filters"]?[3]?["type"] == .string("nin"))
    #expect(fsTool["filters"]?["filters"]?[1]?["filters"]?[0]?["type"] == .string("eq"))
    #expect(fsTool["filters"]?["filters"]?[1]?["filters"]?[0]?["value"] == .bool(true))
    #expect(fsTool["filters"]?["filters"]?[1]?["filters"]?[1]?["type"] == .string("ne"))
    #expect(fsTool["filters"]?["filters"]?[1]?["filters"]?[2]?["type"] == .string("gt"))
    #expect(fsTool["filters"]?["filters"]?[1]?["filters"]?[3]?["type"] == .string("lte"))
    #expect(fsTool["ranking_options"]?["ranker"] == .string("default-2024-11-15"))
    #expect(fsTool["ranking_options"]?["score_threshold"] == .double(0.45))
    #expect(fsTool["ranking_options"]?["hybrid_search"]?["embedding_weight"] == .double(0.7))
    #expect(fsTool["ranking_options"]?["hybrid_search"]?["text_weight"] == .double(0.3))

    // Verify code_interpreter network_policy wire field.
    let ciTool = try #require(body["tools"]?[2])
    #expect(ciTool["container"]?["file_ids"] == .array([.string("file_data")]))
    #expect(ciTool["container"]?["memory_limit"] == .string("16g"))
    #expect(ciTool["container"]?["network_policy"]?["type"] == .string("disabled"))

    // Verify decoded HostedToolOutputs and absence of synthetic GeneratedImage for URL-only image_result.
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        var decodedOutputs: [HostedToolOutput] = []
        var decodedImages: [GeneratedImage] = []
        for entry in response.transcriptEntries {
          guard case .data(let d) = entry else { continue }
          if d.contentType == .remoteHostedToolOutput {
            decodedOutputs.append(try HostedToolOutput(d))
          } else if d.contentType.conforms(to: .image) {
            decodedImages.append(try GeneratedImage(d))
          }
        }
        #expect(decodedImages.isEmpty)
        try #require(decodedOutputs.count == 2)

        if case .webSearch(let ws) = decodedOutputs[0].kind {
          #expect(
            ws.results
              == [
                .image(
                  .init(
                    imageURL: "https://cdn.example/bridge.jpg",
                    sourceWebsiteURL: "https://example.com/bridge",
                    thumbnailURL: "https://cdn.example/bridge-thumb.jpg",
                    caption: "Golden Gate Bridge at sunset",
                    imageWidth: 2400,
                    imageHeight: 1600,
                    thumbnailWidth: 640,
                    thumbnailHeight: 427,
                  )),
                .image(
                  .init(
                    imageURL: "https://cdn.example/bridge-2.jpg",
                    sourceWebsiteURL: "https://example.com/bridge-2",
                  )),
                .text(.init(url: "https://example.com/bridge", title: "Bridge Guide", snippet: "Sunset viewpoints")),
              ])
        } else {
          Issue.record("Expected webSearch HostedToolOutput")
        }

        if case .fileSearch(let fs) = decodedOutputs[1].kind {
          try #require(fs.results.count == 1)
          #expect(
            fs.results[0].attributes
              == [
                "category": .string("blog"),
                "published_ts": .integer(1_704_067_200),
                "weight": .double(1.25),
                "featured": .bool(true),
              ])
        } else {
          Issue.record("Expected fileSearch HostedToolOutput")
        }
      }
    #endif

    // Verify explicit includesResults overrides: `false` suppresses on image search, `true` enables on text search.
    let suppressModel = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [.webSearch(.init(searchContentTypes: [.image], includesResults: false))],
    )
    try await LanguageModelSession(model: suppressModel).respond(to: "No raw results")
    let suppressBody = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(suppressBody["include"] == .array([.string("web_search_call.action.sources")]))

    let forceResultsModel = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [.webSearch(.init(includesSources: false, includesResults: true))],
    )
    try await LanguageModelSession(model: forceResultsModel).respond(to: "Raw text results")
    let forceBody = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    #expect(forceBody["include"] == .array([.string("web_search_call.results")]))

    // An empty settings object does not itself request additional results.
    let emptyImageSettingsModel = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [.webSearch(.init(imageSettings: .init()))],
    )
    try await LanguageModelSession(model: emptyImageSettingsModel).respond(to: "Plain text search")
    let emptyImageBody = try TestJSON.parse(try #require(transport.recordedRequests[3].body))
    #expect(emptyImageBody["include"] == .array([.string("web_search_call.action.sources")]))
    #expect(emptyImageBody["tools"]?[0]?["image_settings"] == .object([:]))

    // Shared UserLocation and FileSearchAttributeValue are identical across nested typealiases.
    let sharedLocation = UserLocation(city: "Tokyo", country: "JP")
    let chatLocation: OpenAIChatCompletionsModel.WebSearchOptions.UserLocation = sharedLocation
    let responsesLocation: OpenAIResponsesModel.HostedTool.WebSearch.UserLocation = chatLocation
    #expect(responsesLocation == sharedLocation)
    let sharedAttr: FileSearchAttributeValue = .string("legal")
    let responsesAttr: OpenAIResponsesModel.HostedTool.FileSearch.AttributeValue = sharedAttr
    if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
      let outputAttr: HostedToolOutput.FileSearch.AttributeValue = responsesAttr
      #expect(outputAttr == sharedAttr)
    }
  }

  @Test("Responses preserves each automatic container list independently, including explicit empty arrays")
  func containerListPresence() async throws {
    let response = try StubHTTPResponse.sseFixture(named: "openai-responses-basic-stream.sse")
    let transport = StubHTTPTransport(Array(repeating: response, count: 3))
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let defaults = endpoint.responsesModel(id: "m", hostedTools: [.codeInterpreter(), .shell()])
    let files = endpoint.responsesModel(
      id: "m",
      hostedTools: [
        .codeInterpreter(.init(container: .auto(fileIDs: []))),
        .shell(.init(environment: .auto(fileIDs: []))),
      ],
    )
    let skills = endpoint.responsesModel(
      id: "m", hostedTools: [.codeInterpreter(), .shell(.init(environment: .auto(skills: [])))],
    )
    let models = [defaults, files, skills]
    #expect(Set(models.map(\.executorConfiguration)).count == 3)
    for model in models {
      try await LanguageModelSession(model: model).respond(to: "Run")
    }
    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 3)
    #expect(bodies[0]["tools"]?[0]?["container"] == .object(["type": .string("auto")]))
    #expect(bodies[0]["tools"]?[1]?["environment"] == .object(["type": .string("container_auto")]))
    #expect(bodies[1]["tools"]?[0]?["container"]?["file_ids"] == .array([]))
    #expect(bodies[1]["tools"]?[1]?["environment"]?["file_ids"] == .array([]))
    #expect(bodies[1]["tools"]?[1]?["environment"]?["skills"] == nil)
    #expect(bodies[2]["tools"]?[1]?["environment"]?["file_ids"] == nil)
    #expect(bodies[2]["tools"]?[1]?["environment"]?["skills"] == .array([]))
  }

  @Test("Responses validates automatic container resource limits without truncating the lists")
  func containerListLimits() throws {
    typealias HostedTool = OpenAIResponsesModel.HostedTool
    let endpoint = RemoteEndpoint.openAI(authentication: .none)
    let files = (0..<50).map { "file_\($0)" }
    let skills = (0..<200).map { HostedTool.Shell.Skill.reference(skillID: "skill_\($0)") }
    let atLimit = endpoint.responsesModel(
      id: "m",
      hostedTools: [
        .codeInterpreter(.init(container: .auto(fileIDs: files))),
        .shell(.init(environment: .auto(fileIDs: files, skills: skills))),
      ],
    )
    _ = try OpenAIResponsesModel.Executor(configuration: atLimit.executorConfiguration)
    let invalid: [HostedTool] = [
      .codeInterpreter(.init(container: .auto(fileIDs: files + ["extra"]))),
      .shell(.init(environment: .auto(fileIDs: files + ["extra"]))),
      .shell(.init(environment: .auto(skills: skills + [.reference(skillID: "extra")]))),
    ]
    for tool in invalid {
      let model = endpoint.responsesModel(id: "m", hostedTools: [tool])
      #expect {
        _ = try OpenAIResponsesModel.Executor(configuration: model.executorConfiguration)
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }
    }
  }

  @Test("Responses rejects unknown container tiers, image quality and file search rankers")
  func unknownHostedToolSettings() {
    typealias Tool = OpenAIResponsesModel.HostedTool
    #expect(Tool.ContainerMemoryLimit(rawValue: "4gb") == nil)
    #expect(Tool.ImageGeneration.Quality(rawValue: "ultra") == nil)
    #expect(Tool.FileSearch.Ranker(rawValue: "autoo") == nil)
  }

  @Test("Responses search versions cannot name other tools or cross search families")
  func searchWireTypes() throws {
    typealias Standard = OpenAIResponsesModel.HostedTool.WebSearch.WireType
    typealias Preview = OpenAIResponsesModel.HostedTool.WebSearchPreview.WireType
    let decoder = JSONDecoder()
    for name in [
      "local_shell", "image_generation", "function", "tool_search", "custom_search", "web_search_2099_01_01",
    ] {
      #expect(Standard(rawValue: name) == nil)
      #expect(Preview(rawValue: name) == nil)
    }
    let standard = try JSONEncoder().encode(Standard.webSearch20250826)
    let preview = try JSONEncoder().encode(Preview.webSearchPreview20250311)
    #expect(throws: DecodingError.self) { try decoder.decode(Standard.self, from: preview) }
    #expect(throws: DecodingError.self) { try decoder.decode(Preview.self, from: standard) }
  }

  @Test("Responses selects and disables standard and preview search independently, preserving pinned versions")
  func searchToolSelection() async throws {
    typealias Controls = OpenAIResponsesModel.TurnControls
    let response = try StubHTTPResponse.sseFixture(named: "openai-responses-basic-stream.sse")
    let transport = StubHTTPTransport(Array(repeating: response, count: 3))
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let model = endpoint.responsesModel(
      id: "m",
      hostedTools: [
        .webSearch(.init(wireType: .webSearch20250826, allowedDomains: [], includesSources: false)),
        .webSearchPreview(
          .init(wireType: .webSearchPreview20250311, searchContextSize: .low, userLocation: .init(city: "Tokyo"))),
      ],
    )
    let session = LanguageModelSession(model: model)
    let preview = Controls(toolChoice: .hostedTool(.webSearchPreview), disabledHostedTools: [.webSearch])
    try await session.respond(to: "Preview only", metadata: preview.requestMetadata)
    let standard = Controls(
      toolChoice: .allowedTools(mode: .auto, tools: [.hostedTool(.webSearch)]),
      disabledHostedTools: [.webSearchPreview],
    )
    try await session.respond(to: "Standard only", metadata: standard.requestMetadata)
    let previewOnly = endpoint.responsesModel(id: "m", hostedTools: [.webSearchPreview()])
    try await LanguageModelSession(model: previewOnly).respond(to: "Default preview")
    await #expect {
      _ = try await LanguageModelSession(model: previewOnly).respond(
        to: "Unauthorized", metadata: Controls(toolChoice: .hostedTool(.webSearch)).requestMetadata,
      )
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }

    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 3)
    #expect(
      bodies[0]["tools"]?.arrayValue == [
        .object([
          "type": .string("web_search_preview_2025_03_11"),
          "search_context_size": .string("low"),
          "user_location": .object(["type": .string("approximate"), "city": .string("Tokyo")]),
        ])
      ])
    #expect(bodies[0]["tool_choice"] == .object(["type": .string("web_search_preview_2025_03_11")]))
    #expect(bodies[0]["include"] == .array([.string("web_search_call.action.sources")]))
    #expect(
      bodies[1]["tools"]?.arrayValue == [
        .object(["type": .string("web_search_2025_08_26"), "filters": .object(["allowed_domains": .array([])])])
      ])
    #expect(bodies[1]["tool_choice"]?["tools"]?[0]?["type"] == .string("web_search_2025_08_26"))
    #expect(bodies[1]["include"] == nil)
    #expect(bodies[2]["tools"]?.arrayValue == [.object(["type": .string("web_search_preview")])])
  }

  @Test("Responses preserves explicit empty search filters and nested options, but omits nil fields")
  func searchParameterPresence() async throws {
    let response = try StubHTTPResponse.sseFixture(named: "openai-responses-basic-stream.sse")
    let transport = StubHTTPTransport(Array(repeating: response, count: 4))
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let searches: [OpenAIResponsesModel.HostedTool.WebSearch] = [
      .init(), .init(allowedDomains: []), .init(blockedDomains: []),
      .init(allowedDomains: [], blockedDomains: [], userLocation: .init(city: "", region: " West ")),
    ]
    for search in searches {
      let model = endpoint.responsesModel(
        id: "m",
        hostedTools: [
          .webSearch(search), .fileSearch(.init(vectorStoreIDs: ["vs"], rankingOptions: .init())),
        ],
      )
      try await LanguageModelSession(model: model).respond(to: "Search")
    }
    let bodies = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body)) }
    try #require(bodies.count == 4)
    #expect(bodies[0]["tools"]?[0]?["filters"] == nil)
    #expect(bodies[0]["tools"]?[0]?["image_settings"] == nil)
    #expect(bodies[0]["tools"]?[1]?["ranking_options"] == .object([:]))
    #expect(bodies[1]["tools"]?[0]?["filters"] == .object(["allowed_domains": .array([])]))
    #expect(bodies[2]["tools"]?[0]?["filters"] == .object(["blocked_domains": .array([])]))
    #expect(
      bodies[3]["tools"]?[0]?["filters"] == .object(["allowed_domains": .array([]), "blocked_domains": .array([])]))
    #expect(bodies[3]["tools"]?[0]?["user_location"]?["city"] == .string(""))
    #expect(bodies[3]["tools"]?[0]?["user_location"]?["region"] == .string(" West "))
  }

  @Test("Chat rejects a blank voice at executor creation", arguments: ["", " \n\t"])
  func blankAudioVoice(_ voice: String) {
    let model = RemoteEndpoint.openAI(authentication: .none).chatModel(id: "m") { $0.audio = .init(voice: voice) }
    #expect {
      _ = try OpenAIChatCompletionsModel.Executor(configuration: model.executorConfiguration)
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }
  }

  @Test("Responses validates domain filters, image settings and GIF limits at executor creation")
  func responsesImageAndSearchConfiguration() throws {
    let endpoint = RemoteEndpoint.openAI(authentication: .none)
    let domains = (0..<100).map { "d\($0).example.org" }
    let oversized = domains + ["extra.example.org"]
    var ranking = OpenAIResponsesModel.HostedTool.FileSearch.RankingOptions(scoreThreshold: 0)
    ranking.scoreThreshold = -.infinity
    let invalid: [OpenAIResponsesModel.HostedTool] = [
      .webSearch(.init(searchContentTypes: [])),
      .webSearch(.init(allowedDomains: ["example.org", "  "])),
      .webSearch(.init(blockedDomains: [""])),
      .webSearch(.init(allowedDomains: oversized)),
      .webSearch(.init(blockedDomains: oversized)),
      .webSearch(.init(allowedDomains: ["https://example.org/"])),
      .webSearch(.init(wireType: .webSearch20250826, blockedDomains: ["HTTP://example.org"])),
      .fileSearch(.init(vectorStoreIDs: ["vs"], maxNumResults: 0)),
      .fileSearch(.init(vectorStoreIDs: ["vs"], maxNumResults: 51)),
      .fileSearch(.init(vectorStoreIDs: ["vs"], rankingOptions: ranking)),
      .fileSearch(.init(vectorStoreIDs: ["vs"], rankingOptions: .init(scoreThreshold: .nan))),
      .fileSearch(.init(vectorStoreIDs: ["vs"], rankingOptions: .init(scoreThreshold: 1.01))),
      .imageGeneration(.init(outputCompression: -1)),
      .imageGeneration(.init(outputCompression: 101)),
      .imageGeneration(.init(partialImages: -1)),
      .imageGeneration(.init(partialImages: 4)),
      .imageGeneration(.init(model: "\n")),
      .imageGeneration(.init(background: .transparent, outputFormat: .jpeg)),
      .imageGeneration(.init(size: "")),
      .imageGeneration(.init(frameCount: 2)),
      .imageGeneration(.init(outputFormat: .png, frameDurationMs: 100)),
      .imageGeneration(.init(outputFormat: .gif, frameCount: 1)),
      .imageGeneration(.init(outputFormat: .gif, frameCount: 17)),
      .imageGeneration(.init(outputFormat: .gif, frameDurationMs: 19)),
      .imageGeneration(.init(outputFormat: .gif, frameDurationMs: 2001)),
      .imageGeneration(.init(outputFormat: .gif, outputCompression: 0)),
      .imageGeneration(.init(outputFormat: .gif, partialImages: 1)),
    ]
    for tool in invalid {
      let model = endpoint.responsesModel(id: "m", hostedTools: [tool])
      #expect {
        _ = try OpenAIResponsesModel.Executor(configuration: model.executorConfiguration)
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }
    }
    for search in [
      OpenAIResponsesModel.HostedTool.WebSearch(allowedDomains: domains), .init(blockedDomains: domains),
    ] {
      let model = endpoint.responsesModel(id: "m", hostedTools: [.webSearch(search)])
      _ = try OpenAIResponsesModel.Executor(configuration: model.executorConfiguration)
    }
    for (count, duration) in [(2, 20), (16, 2000)] {
      let model = endpoint.responsesModel(
        id: "m",
        hostedTools: [
          .webSearch(.init(blockedDomains: [])),
          .imageGeneration(
            .init(size: "auto", outputFormat: .gif, partialImages: 0, frameCount: count, frameDurationMs: duration)),
        ],
      )
      _ = try OpenAIResponsesModel.Executor(configuration: model.executorConfiguration)
    }
  }

  @Test("Invalid hosted shell and fine-grained tool options fail before authentication")
  func responsesFineGrainedValidationFailsBeforeAuth() async throws {
    let failAuth = RemoteAuthentication.apiKey {
      Issue.record("Invalid hosted tool configuration must fail before authentication")
      throw CancellationError()
    }
    let transport = StubHTTPTransport()
    let endpoint = RemoteEndpoint.openAI(authentication: failAuth, transport: transport)

    let invalidModels: [OpenAIResponsesModel] = [
      // Empty / whitespace allowlist domains on shell & code_interpreter
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.shell(.init(environment: .auto(networkPolicy: .allowlist(allowedDomains: []))))],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.codeInterpreter(.init(container: .auto(networkPolicy: .allowlist(allowedDomains: ["  "]))))],
      ),
      // Blank existing container IDs and blank container fileIDs
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.shell(.init(environment: .existing(" ")))],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.codeInterpreter(.init(container: .existing("")))],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.shell(.init(environment: .auto(fileIDs: [" "])))],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.codeInterpreter(.init(container: .auto(fileIDs: [""])))],
      ),
      // Blank skill ID or blank skill version
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.shell(.init(environment: .auto(skills: [.reference(skillID: "")])))],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.shell(.init(environment: .auto(skills: [.reference(skillID: "s1", version: "  ")])))],
      ),
      // Empty vectorStoreIDs & invalid file_search filters / hybridSearch
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.fileSearch(.init(vectorStoreIDs: []))],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [
          .fileSearch(.init(vectorStoreIDs: ["vs_1"], filters: .equals(key: " ", value: .string("a"))))
        ],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.fileSearch(.init(vectorStoreIDs: ["vs_1"], filters: .and([])))],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.fileSearch(.init(vectorStoreIDs: ["vs_1"], filters: .in(key: "k", values: [])))],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.fileSearch(.init(vectorStoreIDs: ["vs_1"], filters: .in(key: "k", values: [.bool(true)])))],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [
          .fileSearch(.init(vectorStoreIDs: ["vs_1"], filters: .greaterThan(key: "k", value: .bool(false))))
        ],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [
          .fileSearch(.init(vectorStoreIDs: ["vs_1"], filters: .equals(key: "k", value: .double(.nan))))
        ],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [
          .fileSearch(
            .init(
              vectorStoreIDs: ["vs_1"],
              rankingOptions: .init(hybridSearch: .init(embeddingWeight: 0.0, textWeight: 0.0)),
            ))
        ],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [
          .fileSearch(
            .init(
              vectorStoreIDs: ["vs_1"],
              rankingOptions: .init(hybridSearch: .init(embeddingWeight: -0.5, textWeight: 1.0)),
            ))
        ],
      ),
      // Invalid web_search imageSettings.maxResults
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.webSearch(.init(imageSettings: .init(maxResults: 0)))],
      ),
      // Invalid top-level maxToolCalls
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        configure: { $0.options = .init(maxToolCalls: 0) },
      ),
      // Duplicate hosted tool kind
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.webSearch(), .webSearch()],
      ),
      endpoint.responsesModel(
        id: "gpt-6.3-astra",
        hostedTools: [.webSearchPreview(), .webSearchPreview(.init(wireType: .webSearchPreview20250311))],
      ),
    ]

    for model in invalidModels {
      do {
        _ = try OpenAIResponsesModel.Executor(configuration: model.executorConfiguration)
        Issue.record("Expected invalidConfiguration at Executor.init(configuration:)")
      } catch RemoteModelError.invalidConfiguration {
        // expected
      }
      do {
        try await LanguageModelSession(model: model).respond(to: "Test")
        Issue.record("Expected invalidConfiguration")
      } catch RemoteModelError.invalidConfiguration {
        // expected
      }
    }

    // Unauthorized `.shell` in TurnControls also fails before auth.
    let noShellModel = endpoint.responsesModel(id: "gpt-6.3-astra", hostedTools: [.webSearch()])
    do {
      try await LanguageModelSession(model: noShellModel).respond(
        to: "Run shell",
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.shell)).requestMetadata,
      )
      Issue.record("Expected invalidRequest")
    } catch RemoteModelError.invalidRequest {
      // expected
    }

    let gifModel = endpoint.responsesModel(id: "m", hostedTools: [.imageGeneration(.init(outputFormat: .gif))])
    await #expect {
      _ = try await LanguageModelSession(model: gifModel).respond(
        to: "Edit", metadata: OpenAIResponsesModel.TurnControls(imageGenerationMask: .fileID("mask")).requestMetadata,
      )
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }

    #expect(transport.recordedRequests.isEmpty)
  }

  @Test(
    "Responses hosted shell and network-enabled container tools cross the retry barrier and never duplicate side effects"
  )
  func responsesContainerSideEffectRetryBarrier() async throws {
    let retryPolicy = RetryPolicy(maxRetries: 2)

    // 1. Receiving buffered shell stdout crosses the commit barrier so a premature EOF never retries.
    let droppedAfterShellStdoutSSE = """
      event: response.output_item.added
      data: {"type":"response.output_item.added","output_index":0,"item":{"type":"shell_call","call_id":"call_r1","status":"completed","action":{"commands":["curl https://api.example"]}}}

      event: response.shell_call_output_content.delta
      data: {"type":"response.shell_call_output_content.delta","output_index":1,"item_id":"sho_r1","command_index":0,"delta":{"stdout":"posted\\n","stderr":""}}

      """
    let shellDropTransport = StubHTTPTransport([
      .stream(chunks: [Data(droppedAfterShellStdoutSSE.utf8)], trailingError: URLError(.networkConnectionLost)),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let autoShellModel = RemoteEndpoint.openAI(authentication: .none, transport: shellDropTransport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [.shell()],
      configure: { $0.options = .init(execution: .init(retryPolicy: retryPolicy)) },
    )
    await #expect(throws: RemoteModelError.self) {
      try await LanguageModelSession(model: autoShellModel).respond(to: "Run command")
    }
    #expect(shellDropTransport.recordedRequests.count == 1)

    // 2. Network-allowlisted shell / code_interpreter commits upon HTTP 200 acceptance (no retry on stream drop
    //    even before shell_call arrives), while pre-acceptance HTTP 503 still retries per ExecutionPolicy.
    let droppedAfterCreatedSSE = """
      event: response.created
      data: {"type":"response.created","response":{"id":"resp_net","status":"in_progress"}}

      """
    let netDropTransport = StubHTTPTransport([
      .stream(chunks: [Data(droppedAfterCreatedSSE.utf8)], trailingError: URLError(.networkConnectionLost)),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let netShellModel = RemoteEndpoint.openAI(authentication: .none, transport: netDropTransport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [
        .shell(.init(environment: .auto(networkPolicy: .allowlist(allowedDomains: ["api.example"]))))
      ],
      configure: { $0.options = .init(execution: .init(retryPolicy: retryPolicy)) },
    )
    await #expect(throws: RemoteModelError.self) {
      try await LanguageModelSession(model: netShellModel).respond(to: "POST payload")
    }
    #expect(netDropTransport.recordedRequests.count == 1)

    let preAcceptRetryTransport = StubHTTPTransport([
      .json(statusCode: 503, body: #"{"error":{"message":"unavailable"}}"#),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let netCodeModel = RemoteEndpoint.openAI(authentication: .none, transport: preAcceptRetryTransport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [
        .codeInterpreter(.init(container: .auto(networkPolicy: .allowlist(allowedDomains: ["pypi.org"]))))
      ],
      configure: { $0.options = .init(execution: .init(retryPolicy: retryPolicy)) },
    )
    let recovered = try await LanguageModelSession(model: netCodeModel).respond(to: "Run script")
    #expect(!recovered.content.isEmpty)
    #expect(preAcceptRetryTransport.recordedRequests.count == 2)

    // 3. Restricting toolChoice away from the network-enabled shell (e.g. `.hostedTool(.webSearch)`)
    //    preserves pre-output retries on that turn.
    let restrictedRetryTransport = StubHTTPTransport([
      .stream(chunks: [Data(droppedAfterCreatedSSE.utf8)], trailingError: URLError(.networkConnectionLost)),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let mixedModel = RemoteEndpoint.openAI(authentication: .none, transport: restrictedRetryTransport).responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [
        .webSearch(),
        .shell(.init(environment: .auto(networkPolicy: .allowlist(allowedDomains: ["api.example"])))),
      ],
      configure: { $0.options = .init(execution: .init(retryPolicy: retryPolicy)) },
    )
    let searchReply = try await LanguageModelSession(model: mixedModel).respond(
      to: "Search only",
      metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.webSearch)).requestMetadata,
    )
    #expect(!searchReply.content.isEmpty)
    #expect(restrictedRetryTransport.recordedRequests.count == 2)
  }

  @Test(
    "Responses replays paired shell_call and shell_call_output in wire order across local tool continuations and same-origin turns"
  )
  func responsesShellReplayAcrossToolContinuationAndOriginIsolation() async throws {
    // Round 1: hosted shell runs first, then the model calls a local Swift Tool in the same response.
    let round1JSON = """
      {
        "id": "resp_sh_loop_1",
        "status": "completed",
        "usage": {"input_tokens": 12, "output_tokens": 18, "total_tokens": 30},
        "output": [
          {
            "id": "sh_loop_1",
            "type": "shell_call",
            "call_id": "call_sh_loop",
            "status": "completed",
            "environment": {"type": "container_reference", "container_id": "cntr_loop"},
            "action": {"commands": ["cat city.txt"]}
          },
          {
            "id": "sho_loop_1",
            "type": "shell_call_output",
            "call_id": "call_sh_loop",
            "status": "completed",
            "output": [{"stdout": "Tokyo\\n", "stderr": "", "outcome": {"type": "exit", "exit_code": 0}}]
          },
          {
            "id": "fc_loop_1",
            "type": "function_call",
            "call_id": "call_weather_1",
            "name": "get_weather",
            "arguments": "{\\"city\\":\\"Tokyo\\"}"
          }
        ]
      }
      """
    let round2JSON = """
      {
        "id": "resp_sh_loop_2",
        "status": "completed",
        "usage": {"input_tokens": 30, "output_tokens": 10, "total_tokens": 40},
        "output": [
          {
            "id": "msg_loop_2",
            "type": "message",
            "role": "assistant",
            "content": [{"type": "output_text", "text": "Tokyo is 22C."}]
          }
        ]
      }
      """
    let turn2JSON = """
      {
        "id": "resp_sh_turn_2",
        "status": "completed",
        "output": [
          {"id": "msg_turn_2", "type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Done."}]}
        ]
      }
      """

    let transport = StubHTTPTransport([
      .json(statusCode: 200, body: round1JSON),
      .json(statusCode: 200, body: round2JSON),
      .json(statusCode: 200, body: turn2JSON),
      .json(statusCode: 200, body: turn2JSON),
    ])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let model = endpoint.responsesModel(
      id: "gpt-6.3-astra",
      hostedTools: [.shell()],
    )
    let session = LanguageModelSession(model: model, tools: [WeatherLookupTool()])
    let first = try await session.respond(to: "Check city.txt and fetch weather")
    #expect(first.content == "Tokyo is 22C.")

    // Verify Round 2 continuation replays [user, shell_call, shell_call_output, function_call, function_call_output] in exact wire order.
    try #require(transport.recordedRequests.count == 2)
    let round2Body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let round2Inputs = try #require(round2Body["input"]?.arrayValue)
    #expect(
      round2Inputs.compactMap { $0["type"]?.stringValue }
        == ["message", "shell_call", "shell_call_output", "function_call", "function_call_output"])
    #expect(round2Inputs[1]["call_id"] == .string("call_sh_loop"))
    #expect(round2Inputs[1]["action"]?["commands"] == .array([.string("cat city.txt")]))
    #expect(round2Inputs[2]["call_id"] == .string("call_sh_loop"))
    #expect(round2Inputs[2]["output"]?[0]?["stdout"] == .string("Tokyo\n"))

    // Same-origin follow-up turn preserves replayed shell items; foreign origin drops them.
    _ = try await session.respond(to: "Follow up")
    let sameOriginBody = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    let sameOriginTypes = try #require(sameOriginBody["input"]?.arrayValue).compactMap { $0["type"]?.stringValue }
    #expect(sameOriginTypes.contains("shell_call"))
    #expect(sameOriginTypes.contains("shell_call_output"))

    let foreignModel = endpoint.responsesModel(id: "gpt-6.2-sol", hostedTools: [.shell()])
    _ = try await LanguageModelSession(model: foreignModel, transcript: session.transcript).respond(to: "Foreign")
    let foreignBody = try TestJSON.parse(try #require(transport.recordedRequests[3].body))
    let foreignTypes = try #require(foreignBody["input"]?.arrayValue).compactMap { $0["type"]?.stringValue }
    #expect(!foreignTypes.contains("shell_call"))
    #expect(!foreignTypes.contains("shell_call_output"))
  }
}
