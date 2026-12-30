#if canImport(FoundationModels, _version: 2.1.14)
  import Foundation
  import FoundationModels
  import RemoteFoundationModels
  import RemoteFoundationModelsTestSupport
  import Testing
  import UniformTypeIdentifiers

  @Suite("Data Entry Types, ModelSupport & Audio Inputs")
  struct DataEntryAndAudioTests {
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

    private static func sampleMP3Data() -> Data {
      Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    private static func sampleOggData() -> Data {
      Data([0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0x00, 0x00])
    }

    @Test(
      "GeneratedImage, GeneratedAudio, ResponseCitations and HostedToolOutput round-trip through Transcript Codable")
    func dataEntryTypesRoundTrip() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
      let image = GeneratedImage(
        id: "img-1",
        contentType: .png,
        data: pngBytes,
        revisedPrompt: "A cybernetic cat",
        isPartial: false,
        size: "1024x1024",
        quality: "high",
        background: "transparent",
        action: "generate",
        source: .imageGeneration,
      )

      let pcmBytes = Data([0x01, 0x00, 0x02, 0x00, 0x03, 0x00, 0x04, 0x00])
      let audio = GeneratedAudio(
        id: "aud-1",
        contentType: .remoteLinearPCM,
        data: pcmBytes,
        transcript: "你好世界",
        sampleRate: 24_000,
        channels: 1,
        bitsPerSample: 16,
        audioID: "audio_123",
        expiresAt: Date(timeIntervalSince1970: 1_900_000_000),
        voice: "alloy",
      )

      // Verify lossless WAV wrapping of linear PCM without altering original audio.data.
      let wav = try audio.wavData()
      #expect(wav.count == 44 + pcmBytes.count)
      #expect(wav.prefix(4) == Data("RIFF".utf8))
      #expect(wav[8..<12] == Data("WAVE".utf8))
      #expect(wav.suffix(pcmBytes.count) == pcmBytes)
      #expect(audio.data == pcmBytes)

      // Non-PCM/non-WAV audio rejects wavData() without transcoding.
      let mp3Audio = GeneratedAudio(contentType: .mp3, data: Self.sampleMP3Data())
      #expect(throws: DataEntryDecodingError.self) {
        _ = try mp3Audio.wavData()
      }

      // Verify citation UTF-8 range resolution on CJK + ZWJ Emoji text.
      let text = "你好👨‍👩‍👧‍👦世界"
      let emojiRange = try #require(text.range(of: "👨‍👩‍👧‍👦"))
      let utf8Start = text.utf8.distance(from: text.utf8.startIndex, to: emojiRange.lowerBound)
      let utf8End = text.utf8.distance(from: text.utf8.startIndex, to: emojiRange.upperBound)
      let citation = ResponseCitations.Citation(
        kind: .url(url: "https://example.com", title: "Example"),
        utf8StartIndex: utf8Start,
        utf8EndIndex: utf8End,
      )
      let resolved = try #require(citation.range(in: text))
      #expect(String(text[resolved]) == "👨‍👩‍👧‍👦")
      // Out-of-bounds or mid-scalar byte offsets safely return nil.
      #expect(
        ResponseCitations.Citation(kind: .filePath(fileID: "f1"), utf8StartIndex: 1, utf8EndIndex: 2).range(in: text)
          == nil)
      #expect(
        ResponseCitations.Citation(kind: .filePath(fileID: "f1"), utf8StartIndex: 999, utf8EndIndex: 1000).range(
          in: text)
          == nil)

      let citations = ResponseCitations(id: "cit-1", responseEntryID: "resp-1", citations: [citation])
      let tool = HostedToolOutput(
        id: "tool-1",
        callID: "ws_1",
        status: "completed",
        kind: .webSearch(
          .init(
            action: "search",
            queries: ["swift 6.4"],
            sources: [.init(url: "https://swift.org", title: "Swift")],
            results: [
              .text(.init(url: "https://swift.org", title: "Swift", snippet: "Swift 6.4 release")),
              .image(
                .init(
                  imageURL: "https://swift.org/logo.png",
                  sourceWebsiteURL: "https://swift.org",
                  caption: "Swift logo",
                  imageWidth: 512,
                  imageHeight: 512,
                )),
            ],
          )),
      )
      let shellTool = HostedToolOutput(
        id: "tool-shell",
        callID: "call_sh_1",
        status: "completed",
        kind: .shell(
          .init(
            commands: ["ls -la"],
            containerID: "cntr_1",
            timeoutMs: 10_000,
            maxOutputLength: 4096,
            outputs: [
              .init(stdout: "README.md\n", stderr: "", outcome: .exit(0)),
              .init(stdout: "", stderr: "timeout", outcome: .timeout),
            ],
          )),
      )
      let fileSearchTool = HostedToolOutput(
        id: "tool-fs",
        callID: "fs_1",
        status: "completed",
        kind: .fileSearch(
          .init(
            queries: ["policy"],
            results: [
              .init(
                fileID: "f1",
                filename: "policy.pdf",
                text: "Allowed",
                score: 0.9,
                attributes: [
                  "category": .string("legal"),
                  "year": .integer(2026),
                  "weight": .double(0.75),
                  "active": .bool(true),
                ],
              )
            ],
          )),
      )

      let transcript = Transcript(entries: [
        .data(image.transcriptRepresentation),
        .data(audio.transcriptRepresentation),
        .data(citations.transcriptRepresentation),
        .data(tool.transcriptRepresentation),
        .data(shellTool.transcriptRepresentation),
        .data(fileSearchTool.transcriptRepresentation),
      ])
      let encoded = try JSONEncoder().encode(transcript)
      let decoded = try JSONDecoder().decode(Transcript.self, from: encoded)
      try #require(decoded.count == 6)

      guard case .data(let d0) = decoded[0],
        case .data(let d1) = decoded[1],
        case .data(let d2) = decoded[2],
        case .data(let d3) = decoded[3],
        case .data(let d4) = decoded[4],
        case .data(let d5) = decoded[5]
      else {
        Issue.record("Expected six .data transcript entries")
        return
      }
      #expect(try GeneratedImage(d0) == image)
      #expect(try GeneratedAudio(d1) == audio)
      #expect(try ResponseCitations(d2) == citations)
      #expect(try HostedToolOutput(d3) == tool)
      #expect(try HostedToolOutput(d4) == shellTool)
      #expect(try HostedToolOutput(d5) == fileSearchTool)

      // Older persisted HostedToolOutput payloads lacking WebSearch.results / FileSearch.Result.attributes still decode.
      let legacyWebSearchEntry = Transcript.DataEntry(
        id: "legacy-ws",
        contentType: .remoteHostedToolOutput,
        content: Data(
          #"{"isError":false,"kind":{"webSearch":{"_0":{"queries":["swift"],"sources":[]}}}}"#.utf8
        ),
        metadata: GeneratedContent(properties: [:]),
      )
      let decodedLegacyWS = try HostedToolOutput(legacyWebSearchEntry)
      #expect(decodedLegacyWS.kind == .webSearch(.init(queries: ["swift"], results: [])))

      let legacyFileSearchEntry = Transcript.DataEntry(
        id: "legacy-fs",
        contentType: .remoteHostedToolOutput,
        content: Data(
          #"{"isError":false,"kind":{"fileSearch":{"_0":{"queries":["q"],"results":[{"fileID":"f1"}]}}}}"#.utf8
        ),
        metadata: GeneratedContent(properties: [:]),
      )
      let decodedLegacyFS = try HostedToolOutput(legacyFileSearchEntry)
      #expect(
        decodedLegacyFS.kind == .fileSearch(.init(queries: ["q"], results: [.init(fileID: "f1", attributes: [:])])))

      // Wrong UTType fails decoding cleanly with content-free default description and CustomStringConvertible.
      do {
        _ = try GeneratedImage(d1)
        Issue.record("Expected unexpectedContentType error")
      } catch let error as DataEntryDecodingError {
        let desc = error.errorDescription ?? ""
        #expect(String(describing: error) == desc)
        #expect(!desc.contains(d1.contentType.identifier))
      }
      for sample in [
        DataEntryDecodingError.invalidPayload(message: "private-token"),
        DataEntryDecodingError.unsupportedWAVConversion(contentType: "com.private.codec"),
      ] {
        #expect(String(describing: sample) == sample.errorDescription)
        #expect(!String(describing: sample).contains("private"))
      }
      #expect(throws: DataEntryDecodingError.self) {
        _ = try ResponseCitations(d0)
      }

      // wavData() validates PCM parameters and whole-frame blockAlign safely without trapping or wrapping.
      for invalid in [
        GeneratedAudio(contentType: .remoteLinearPCM, data: pcmBytes, sampleRate: 0),
        GeneratedAudio(contentType: .remoteLinearPCM, data: pcmBytes, channels: 70_000),
        GeneratedAudio(contentType: .remoteLinearPCM, data: pcmBytes, bitsPerSample: 12),
        GeneratedAudio(contentType: .remoteLinearPCM, data: pcmBytes, channels: 20_000, bitsPerSample: 32),
        GeneratedAudio(contentType: .remoteLinearPCM, data: pcmBytes, sampleRate: 5_000_000_000),
        GeneratedAudio(
          contentType: .remoteLinearPCM, data: Data([1, 2, 3]), sampleRate: 16_000, channels: 1, bitsPerSample: 16,
        ),
        GeneratedAudio(
          contentType: .remoteLinearPCM, data: Data([1, 2, 3, 4, 5, 6]), sampleRate: 16_000, channels: 2,
          bitsPerSample: 16,
        ),
      ] {
        #expect(throws: DataEntryDecodingError.self) {
          _ = try invalid.wavData()
        }
      }

      // Public-field Equatable and Hashable ignore hidden internal replay metadata.
      let rawImageWithInternal = Transcript.DataEntry(
        id: "img-eq",
        contentType: .png,
        content: pngBytes,
        metadata: try GeneratedContent(json: #"{"revisedPrompt":"Cat","gemini.media_step":{"origin":"x"}}"#),
      )
      let decodedImageWithInternal = try GeneratedImage(rawImageWithInternal)
      let plainImage = GeneratedImage(id: "img-eq", contentType: .png, data: pngBytes, revisedPrompt: "Cat")
      let differentTailImage = GeneratedImage(
        id: "img-eq",
        contentType: .png,
        data: Data(repeating: 0xAA, count: 128) + Data([0x01]),
        revisedPrompt: "Cat",
      )
      let differentTailImage2 = GeneratedImage(
        id: "img-eq",
        contentType: .png,
        data: Data(repeating: 0xAA, count: 128) + Data([0x02]),
        revisedPrompt: "Cat",
      )
      #expect(decodedImageWithInternal == plainImage)
      #expect(Set([decodedImageWithInternal, plainImage]).count == 1)
      #expect(Set([differentTailImage, differentTailImage2]).count == 2)

      let rawAudioWithInternal = Transcript.DataEntry(
        id: "aud-eq",
        contentType: .remoteLinearPCM,
        content: pcmBytes,
        metadata: try GeneratedContent(json: #"{"voice":"alloy","rfm.origin":"origin-1"}"#),
      )
      let decodedAudioWithInternal = try GeneratedAudio(rawAudioWithInternal)
      let plainAudio = GeneratedAudio(id: "aud-eq", contentType: .remoteLinearPCM, data: pcmBytes, voice: "alloy")
      #expect(decodedAudioWithInternal == plainAudio)
      #expect(Set([decodedAudioWithInternal, plainAudio]).count == 1)

      let rawToolWithInternal = Transcript.DataEntry(
        id: "tool-eq",
        contentType: .remoteHostedToolOutput,
        content: tool.transcriptRepresentation.content,
        metadata: try GeneratedContent(json: #"{"toolKind":"web_search","rfm.origin":"origin-1"}"#),
      )
      let decodedToolWithInternal = try HostedToolOutput(rawToolWithInternal)
      var plainTool = tool
      plainTool.id = "tool-eq"
      #expect(decodedToolWithInternal == plainTool)
      #expect(Set([decodedToolWithInternal, plainTool]).count == 1)

      let citationsCopy = ResponseCitations(id: "cit-1", responseEntryID: "resp-1", citations: [citation])
      #expect(Set([citations, citationsCopy]).count == 1)

      // ModelSupport format enums conform to CaseIterable and single-string Codable.
      #expect(ModelSupport.DocumentFormat.allCases.count == 11)
      let encoder = JSONEncoder()
      let decoder = JSONDecoder()
      for docFormat in ModelSupport.DocumentFormat.allCases {
        let data = try encoder.encode(docFormat)
        #expect(try decoder.decode(ModelSupport.DocumentFormat.self, from: data) == docFormat)
      }
      for audioIn in ModelSupport.AudioInputFormat.allCases {
        let data = try encoder.encode(audioIn)
        #expect(try decoder.decode(ModelSupport.AudioInputFormat.self, from: data) == audioIn)
      }
      for imageOut in ModelSupport.ImageOutputFormat.allCases {
        let data = try encoder.encode(imageOut)
        #expect(try decoder.decode(ModelSupport.ImageOutputFormat.self, from: data) == imageOut)
      }
      for audioOut in ModelSupport.AudioOutputFormat.allCases {
        let data = try encoder.encode(audioOut)
        #expect(try decoder.decode(ModelSupport.AudioOutputFormat.self, from: data) == audioOut)
      }

      // Dynamic `UTType(mimeType: "audio/opus")` parity across GeneratedAudio and ModelSupport.
      if let opusMimeType = UTType(mimeType: "audio/opus") {
        let opusEntry = Transcript.DataEntry(
          id: "op-1", contentType: opusMimeType, content: Data([0x4F, 0x67, 0x67, 0x53]),
        )
        #expect(try GeneratedAudio(opusEntry).contentType == opusMimeType)
        let chat = RemoteEndpoint.openAI(authentication: .none).chatModel(id: "gpt-audio-1.5")
        #expect(try await chat.supportsDataEntryType(opusMimeType))
      }
    }

    @Test("ModelSupport presets drive supportsDataEntryType and reject undeclared outputs")
    func dataEntryTypeSupport() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let openAI = RemoteEndpoint.openAI(authentication: .none)
      let responses = openAI.responsesModel(id: "gpt-5")
      let chat = openAI.chatModel(id: "gpt-audio-1.5")
      let gemini = RemoteEndpoint.gemini(authentication: .none).interactionsModel(id: "gemini-3")
      let neutral = openAI.responsesModel(id: "gpt-5", support: .default)

      #expect(try await responses.supportsDataEntryType(.png))
      #expect(try await responses.supportsDataEntryType(.svg))
      #expect(try await responses.supportsDataEntryType(.remoteResponseCitations))
      #expect(try await responses.supportsDataEntryType(.remoteHostedToolOutput))
      #expect(try await responses.supportsDataEntryType(.wav) == false)

      #expect(try await chat.supportsDataEntryType(.wav))
      #expect(try await chat.supportsDataEntryType(.mp3))
      #expect(try await chat.supportsDataEntryType(.remoteLinearPCM))
      #expect(try await chat.supportsDataEntryType(.remoteResponseCitations))
      #expect(try await chat.supportsDataEntryType(.png) == false)
      #expect(try await chat.supportsDataEntryType(.remoteHostedToolOutput) == false)

      #expect(try await gemini.supportsDataEntryType(.png))
      #expect(try await gemini.supportsDataEntryType(.wav))
      #expect(try await gemini.supportsDataEntryType(.remoteLinearPCM))
      #expect(try await gemini.supportsDataEntryType(.remoteResponseCitations))
      #expect(try await gemini.supportsDataEntryType(.remoteHostedToolOutput))

      #expect(try await neutral.supportsDataEntryType(.png) == false)
      #expect(try await neutral.supportsDataEntryType(.remoteResponseCitations) == false)
    }

    @Test("Inline audio inputs encode per dialect in prompts and tool results, and validate headers/PCM before auth")
    func audioInputAcrossDialects() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let wav = Self.sampleWAVData()
      let pcm = Data([0x10, 0x00, 0x20, 0x00, 0x30, 0x00, 0x40, 0x00])
      let transport = StubHTTPTransport([
        try .sseFixture(named: "openai-chat-basic-stream.sse"),
        try .sseFixture(named: "openai-responses-basic-stream.sse"),
        try .sseFixture(named: "gemini-text-streaming.sse"),
      ])

      let chat = RemoteEndpoint.openAI(authentication: .none, transport: transport).chatModel(
        id: "gpt-audio-1.5"
      )
      let responses = RemoteEndpoint.openAI(authentication: .none, transport: transport).responsesModel(
        id: "gpt-6.3-astra"
      )
      let gemini = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
        id: "gemini-3"
      )

      // 1. Chat Completions encodes WAV as `input_audio: { data, format: "wav" }`.
      try await LanguageModelSession(model: chat).respond {
        "Transcribe"
        Attachment(data: wav, contentType: .wav)
      }

      // 2. Responses encodes linear PCM with `audio_url` + `format: { type: "audio/pcm", sample_rate }`.
      try await LanguageModelSession(model: responses).respond {
        "Analyze"
        Attachment(linearPCMData: pcm, sampleRate: 16_000)
      }

      // 3. Gemini encodes reused GeneratedAudio cleanly as `{ type: "audio", data, mime_type }`
      //    and preserves `;rate=` for linear PCM inputs.
      let generatedAudio = GeneratedAudio(contentType: .mp3, data: Self.sampleMP3Data(), transcript: "hi")
      try await LanguageModelSession(model: gemini).respond {
        "Listen"
        Attachment(generatedAudio)
        Attachment(linearPCMData: pcm, sampleRate: 16_000)
      }

      try #require(transport.recordedRequests.count == 3)

      let chatBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
      let chatAudioPart = try #require(chatBody["messages"]?[0]?["content"]?[1])
      #expect(chatAudioPart["type"] == .string("input_audio"))
      #expect(chatAudioPart["input_audio"]?["format"] == .string("wav"))
      #expect(chatAudioPart["input_audio"]?["data"] == .string(wav.base64EncodedString()))

      let respBody = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
      let respAudioPart = try #require(respBody["input"]?[0]?["content"]?[1])
      #expect(respAudioPart["type"] == .string("input_audio"))
      #expect(respAudioPart["audio_url"] == .string("data:audio/pcm;base64,\(pcm.base64EncodedString())"))
      #expect(respAudioPart["format"]?["type"] == .string("audio/pcm"))
      #expect(respAudioPart["format"]?["sample_rate"] == .integer(16_000))

      let geminiBody = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
      let geminiAudioPart = try #require(geminiBody["input"]?[0]?["content"]?[1])
      #expect(geminiAudioPart["type"] == .string("audio"))
      #expect(geminiAudioPart["mime_type"] == .string("audio/mpeg"))
      #expect(geminiAudioPart["data"] == .string(Self.sampleMP3Data().base64EncodedString()))
      let geminiPCMPart = try #require(geminiBody["input"]?[0]?["content"]?[2])
      #expect(geminiPCMPart["type"] == .string("audio"))
      #expect(geminiPCMPart["mime_type"] == .string("audio/pcm;rate=16000"))
    }

    @Test("Corrupted audio headers, out-of-range Responses PCM rates, and Chat tool audio fail before authentication")
    func audioValidationFailFast() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let failAuth = RemoteAuthentication.apiKey {
        Issue.record("Invalid audio attachment must fail before authentication")
        throw CancellationError()
      }
      let transport = StubHTTPTransport()
      let responses = RemoteEndpoint.openAI(authentication: failAuth, transport: transport).responsesModel(
        id: "gpt-6.3-astra"
      )
      let chat = RemoteEndpoint.openAI(authentication: failAuth, transport: transport).chatModel(
        id: "gpt-audio-1.5"
      )

      // Invalid WAV header rejected before auth.
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: responses).respond {
          Attachment(data: Data("not-a-wav-file".utf8), contentType: .wav)
        }
      }

      // Out-of-range PCM sample rate on Responses rejected before auth.
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: responses).respond {
          Attachment(linearPCMData: Data([0, 1, 2, 3]), sampleRate: 96_000)
        }
      }

      // Odd-byte PCM and non-positive PCM sampleRate rejected before auth across dialects.
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: responses).respond {
          Attachment(linearPCMData: Data([0, 1, 2]), sampleRate: 16_000)
        }
      }
      let geminiFail = RemoteEndpoint.gemini(authentication: failAuth, transport: transport).interactionsModel(
        id: "gemini-3"
      )
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: geminiFail).respond {
          Attachment(linearPCMData: Data([0, 1, 2, 3]), sampleRate: 0)
        }
      }

      // Stereo or non-16-bit raw PCM GeneratedAudio is rejected before auth instead of corrupting audio.
      let stereoPCM = GeneratedAudio(
        contentType: .remoteLinearPCM, data: Data([0, 1, 2, 3]), sampleRate: 16_000, channels: 2, bitsPerSample: 16,
      )
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: responses).respond {
          Attachment(stereoPCM)
        }
      }
      let pcm24 = GeneratedAudio(
        contentType: .remoteLinearPCM, data: Data([0, 1, 2, 3, 4, 5]), sampleRate: 16_000, channels: 1,
        bitsPerSample: 24,
      )
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: responses).respond {
          Attachment(pcm24)
        }
      }

      // Ogg audio unsupported on Chat Completions rejected before auth.
      let ogg = try #require(UTType(filenameExtension: "ogg"))
      #expect(try await chat.supportsDataAttachmentType(ogg) == false)

      // Chat tool output carrying audio rejected before auth.
      let call = Transcript.ToolCall(id: "c1", toolName: "record", arguments: try GeneratedContent(json: "{}"))
      let wavAttachment = Transcript.DataAttachment(contentType: .wav, content: Self.sampleWAVData())
      let history = Transcript(entries: [
        .prompt(.init(segments: [.text(.init(content: "Record"))])),
        .toolCalls(.init([call])),
        .toolOutput(
          .init(id: call.id, toolName: call.toolName, segments: [.attachment(.init(content: .data(wavAttachment)))])),
      ])
      await #expect(throws: LanguageModelError.self) {
        try await LanguageModelSession(model: chat, transcript: history).respond(to: "Done")
      }

      #expect(transport.recordedRequests.isEmpty)

      // Responses & Gemini tool outputs encode inline audio cleanly.
      let mediaTransport = StubHTTPTransport([
        try .sseFixture(named: "openai-responses-basic-stream.sse"),
        try .sseFixture(named: "gemini-text-streaming.sse"),
      ])
      let respOK = RemoteEndpoint.openAI(authentication: .none, transport: mediaTransport).responsesModel(
        id: "gpt-6.3-astra"
      )
      let geminiOK = RemoteEndpoint.gemini(authentication: .none, transport: mediaTransport).interactionsModel(
        id: "gemini-3"
      )
      try await LanguageModelSession(model: respOK, transcript: history).respond(to: "Done")
      try await LanguageModelSession(model: geminiOK, transcript: history).respond(to: "Done")
      try #require(mediaTransport.recordedRequests.count == 2)
      let respToolBody = try TestJSON.parse(try #require(mediaTransport.recordedRequests[0].body))
      #expect(respToolBody["input"]?[2]?["type"] == .string("function_call_output"))
      #expect(respToolBody["input"]?[2]?["output"]?[0]?["type"] == .string("input_audio"))
      let geminiToolBody = try TestJSON.parse(try #require(mediaTransport.recordedRequests[1].body))
      #expect(geminiToolBody["input"]?[2]?["type"] == .string("function_result"))
      #expect(geminiToolBody["input"]?[2]?["result"]?[0]?["type"] == .string("audio"))
    }
  }
#endif
