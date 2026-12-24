import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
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
  private static func tinyPNGData() -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
      data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
    )!
    let image = ctx.makeImage()!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
  }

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

  // MARK: - OpenAI Responses

  @Test(
    "Responses progressive partial images update in place, pure-media turn succeeds with usage, and explicit Attachment reuses image"
  )
  func responsesProgressivePureMediaAndExplicitReuse() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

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
    let model = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(
        imageEncoding: .losslessPNG,
        hostedTools: [
          .imageGeneration(.init(quality: .high, background: .transparent, outputFormat: .png, partialImages: 1))
        ],
      ),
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
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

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
    let model = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(
        hostedTools: [
          .webSearch(.init(allowedDomains: ["swift.org"])),
          .codeInterpreter(.init(container: .auto(memoryLimit: .fourGB))),
          .fileSearch(.init(vectorStoreIDs: ["vs_1"], includesResults: false)),
        ]
      ),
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
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

    let failAuth = RemoteAuthentication.apiKey {
      Issue.record("Must fail before authentication")
      throw CancellationError()
    }
    let model = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: failAuth, transport: StubHTTPTransport()),
      options: .init(hostedTools: [.webSearch()]),
    )
    let session = LanguageModelSession(model: model)

    // Unauthorized hosted tool rejected before auth.
    await #expect(throws: RemoteModelError.self) {
      try await session.respond(
        to: "Draw",
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.imageGeneration)).requestMetadata,
      )
    }

    // Contradictory GenerationOptions.toolCallingMode (.disallowed) vs forced hosted tool rejected before auth.
    await #expect(throws: RemoteModelError.self) {
      try await session.respond(
        to: "Search",
        options: GenerationOptions(toolCallingMode: .disallowed),
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.webSearch)).requestMetadata,
      )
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
    let retryModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(
        execution: .init(retryPolicy: .init(maxRetries: 2)),
        hostedTools: [.imageGeneration(.init(partialImages: 1))],
      ),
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
    let structModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: .none, transport: structTransport),
      options: .init(hostedTools: [.imageGeneration()]),
    )
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await LanguageModelSession(model: structModel).respond(to: "Draw", generating: GroundedSummary.self)
    }

    // Undeclared DataOutput in ModelSupport causes FoundationModels to reject the emitted DataEntry.
    let rejectTransport = StubHTTPTransport([.json(statusCode: 200, body: pureImgJSON)])
    let noOutputModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: .none, transport: rejectTransport),
      support: .default,
      options: .init(hostedTools: [.imageGeneration()]),
    )
    await #expect(throws: LanguageModelError.self) {
      try await LanguageModelSession(model: noOutputModel).respond(to: "Draw")
    }

    // DynamicProfile sessions receive finalized DataEntry outputs from the adapter on OS 27.2+.
    let profileTransport = StubHTTPTransport([.json(statusCode: 200, body: pureImgJSON)])
    let profileModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: .none, transport: profileTransport),
      options: .init(hostedTools: [.imageGeneration()]),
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
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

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
    let modelDefault = OpenAIChatCompletionsModel(
      id: "gpt-audio-1.5",
      endpoint: .openAI(authentication: .none, transport: transportDefault),
      options: .init(audio: .init(voice: "alloy", format: .wav)),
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
      metadata: OpenAIChatCompletionsModel.TurnControls(disablesAudio: true).requestMetadata,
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

    // 1b. `.pcm16` audio streams (`stream: true` + `stream_options`).
    let pcmTransport = StubHTTPTransport([.stream(chunks: [Data(audioSSE.utf8)])])
    let pcmModel = OpenAIChatCompletionsModel(
      id: "gpt-audio-1.5",
      endpoint: .openAI(authentication: .none, transport: pcmTransport),
      options: .init(audio: .init(voice: "alloy", format: .pcm16)),
    )
    let pcmResp = try await LanguageModelSession(model: pcmModel).respond(to: "Stream PCM")
    #expect(pcmResp.content == "Hello world!")
    let pcmReq = try TestJSON.parse(try #require(pcmTransport.recordedRequests[0].body))
    #expect(pcmReq["stream"] == .bool(true))
    #expect(pcmReq["stream_options"]?["include_usage"] == .bool(true))

    // 2. `.serverIDWhenUnexpired` replays `audio: { id: "audio_abc" }` while unexpired.
    let transportID = StubHTTPTransport([.json(statusCode: 200, body: unaryWavJSON), turn2SSE])
    let modelID = OpenAIChatCompletionsModel(
      id: "gpt-audio-1.5",
      endpoint: .openAI(authentication: .none, transport: transportID),
      options: .init(audio: .init(voice: "alloy", format: .wav), audioReplay: .serverIDWhenUnexpired),
    )
    let sessionID = LanguageModelSession(model: modelID)
    try await sessionID.respond(to: "Say hello")
    try await sessionID.respond(to: "Follow up")
    let reqID2 = try TestJSON.parse(try #require(transportID.recordedRequests[1].body))
    #expect(reqID2["messages"]?[1]?["audio"]?["id"] == .string("audio_abc"))
  }

  @Test("Chat Completions web_search_options delivers nested url_citation annotations as ResponseCitations")
  func chatWebSearchCitations() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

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
    let model = OpenAIChatCompletionsModel(
      id: "gpt-5-search-api",
      endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(
        webSearch: .init(searchContextSize: .medium, userLocation: .init(country: "JP"))
      ),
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
    "Refusals and incomplete partial images never silently succeed, and enveloped citations work on Responses and Chat")
  func refusalIncompleteAndEnvelopedCitations() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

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
    let refusalModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: .none, transport: StubHTTPTransport([.json(body: refusalAfterSearchJSON)])),
      options: .init(hostedTools: [.webSearch()]),
    )
    await #expect(throws: LanguageModelError.self) {
      try await LanguageModelSession(model: refusalModel).respond(to: "Restricted")
    }

    // 2. Partial image followed by response.incomplete must throw streamInterrupted.
    let incompletePartialSSE = """
      event: response.image_generation_call.partial_image
      data: {"type":"response.image_generation_call.partial_image","output_index":0,"item_id":"ig_inc","partial_image_index":0,"partial_image_b64":"\(Data([1,2,3]).base64EncodedString())","output_format":"png"}

      event: response.incomplete
      data: {"type":"response.incomplete","response":{"id":"resp_inc","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"id":"ig_inc","type":"image_generation_call","status":"generating"}]}}

      """
    let incompleteModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(
        authentication: .none,
        transport: StubHTTPTransport([.stream(chunks: [Data(incompletePartialSSE.utf8)])]),
      ),
      options: .init(hostedTools: [.imageGeneration(.init(partialImages: 1))]),
    )
    await #expect(throws: RemoteModelError.self) {
      try await LanguageModelSession(model: incompleteModel).respond(to: "Draw")
    }

    // 2b. Unfinished partial image accompanied by preamble text must STILL throw streamInterrupted.
    let textPlusUnfinishedImageSSE = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","output_index":0,"item_id":"msg_pre","delta":"Drawing your cat..."}

      event: response.image_generation_call.partial_image
      data: {"type":"response.image_generation_call.partial_image","output_index":1,"item_id":"ig_half","partial_image_index":0,"partial_image_b64":"\(Data([1,2,3]).base64EncodedString())","output_format":"png"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_half","status":"completed","output":[{"id":"msg_pre","type":"message","role":"assistant","content":[{"type":"output_text","text":"Drawing your cat..."}]}]}}

      """
    let halfImageModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(
        authentication: .none,
        transport: StubHTTPTransport([.stream(chunks: [Data(textPlusUnfinishedImageSSE.utf8)])]),
      ),
      options: .init(hostedTools: [.imageGeneration(.init(partialImages: 1))]),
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
    let mpModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(
        authentication: .none,
        transport: StubHTTPTransport([.stream(chunks: [Data(codeAndMultiPartSSE.utf8)])]),
      ),
      options: .init(hostedTools: [.codeInterpreter()]),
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
    let respEnvModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: .none, transport: StubHTTPTransport([.json(body: respEnvelopedJSON)])),
      options: .init(hostedTools: [.webSearch()]),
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
    let chatEnvModel = OpenAIChatCompletionsModel(
      id: "gpt-5-search-api",
      endpoint: .openAI(authentication: .none, transport: StubHTTPTransport([.json(body: chatEnvelopedJSON)])),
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

  @Test("Chat unaligned streaming Base64 audio and expired/cross-origin audioReplay fallback work cleanly")
  func chatUnalignedBase64AndExpiredAudioReplay() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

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
    let model = OpenAIChatCompletionsModel(
      id: "gpt-audio-1.5",
      endpoint: endpoint,
      options: .init(audio: .init(voice: "alloy", format: .wav), audioReplay: .serverIDWhenUnexpired),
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
    let otherModel = OpenAIChatCompletionsModel(
      id: "gpt-audio-other",
      endpoint: endpoint,
      options: .init(audioReplay: .serverIDWhenUnexpired),
    )
    try await LanguageModelSession(model: otherModel, transcript: session.transcript).respond(to: "Next")
    let req3 = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    #expect(req3["messages"]?[1]?["audio"] == nil)
  }

  @Test("OpenAI Responses and Chat TurnControls validate conflicts and encode function/allowedTools on OS 27.0+")
  func openAITurnControlsOS270Coverage() async throws {
    let failAuth = RemoteAuthentication.apiKey {
      Issue.record("Invalid TurnControls must fail before authentication")
      throw CancellationError()
    }
    // Responses: disabling all authorized hosted tools contradicts explicit `.required`.
    let respModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: failAuth, transport: StubHTTPTransport()),
      options: .init(hostedTools: [.webSearch()]),
    )
    await #expect(throws: RemoteModelError.self) {
      try await LanguageModelSession(model: respModel).respond(
        to: "Search",
        options: GenerationOptions(toolCallingMode: .required),
        metadata: OpenAIResponsesModel.TurnControls(disabledHostedTools: [.webSearch]).requestMetadata,
      )
    }

    // Chat: TurnControls encodes `.function` and `.allowedTools` and rejects unknown functions before auth.
    let chatTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-basic-stream.sse"),
      try .sseFixture(named: "openai-chat-basic-stream.sse"),
    ])
    let chatModel = OpenAIChatCompletionsModel(
      id: "gpt-4.1",
      endpoint: .openAI(authentication: .none, transport: chatTransport),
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

    let chatFail = OpenAIChatCompletionsModel(
      id: "gpt-4.1",
      endpoint: .openAI(authentication: failAuth, transport: StubHTTPTransport()),
    )
    await #expect(throws: RemoteModelError.self) {
      try await LanguageModelSession(model: chatFail, tools: [WeatherLookupTool()]).respond(
        to: "Bad",
        metadata: OpenAIChatCompletionsModel.TurnControls(toolChoice: .function("unknown")).requestMetadata,
      )
    }

    // Response validation rejects local function calls excluded by TurnControls before Tool.call runs.
    let forbiddenResponsesJSON = """
      {"id":"r_forbid","status":"completed","output":[{"id":"fc_1","type":"function_call","call_id":"call_1","name":"get_weather","arguments":"{\\"city\\":\\"Tokyo\\"}"}]}
      """
    let forbidRespModel = OpenAIResponsesModel(
      id: "gpt-5.4",
      endpoint: .openAI(authentication: .none, transport: StubHTTPTransport([.json(body: forbiddenResponsesJSON)])),
      options: .init(hostedTools: [.webSearch()]),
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
    let forbidChatModel = OpenAIChatCompletionsModel(
      id: "gpt-4.1",
      endpoint: .openAI(authentication: .none, transport: StubHTTPTransport([.json(body: forbiddenChatJSON)])),
    )
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await LanguageModelSession(model: forbidChatModel, tools: [WeatherLookupTool()]).respond(
        to: "No tools",
        metadata: OpenAIChatCompletionsModel.TurnControls(toolChoice: .disallowed).requestMetadata,
      )
    }
  }
}
