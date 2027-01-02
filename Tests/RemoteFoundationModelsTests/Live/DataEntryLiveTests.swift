#if canImport(FoundationModels, _version: 2.1.14)
  import CoreGraphics
  import Foundation
  import FoundationModels
  import ImageIO
  import RemoteFoundationModels
  import RemoteFoundationModelsTestSupport
  import Testing
  import UniformTypeIdentifiers

  @Suite("Live Data Entries, Hosted Tools, and Audio", .tags(.liveNetwork), .serialized)
  struct DataEntryLiveTests {
    private let execution = ExecutionPolicy(requestTimeout: .seconds(120), retryPolicy: .disabled)

    private static func geminiEndpoint() throws -> GeminiEndpoint {
      try .gemini(
        baseURL: GeminiLiveSmokeEnv.baseURL,
        authentication: .apiKey(GeminiLiveSmokeEnv.apiKey),
        transport: StatelessLiveTransport(),
      )
    }

    private static func envModel(_ key: String) -> String? {
      let raw = (ProcessInfo.processInfo.environment[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return raw.isEmpty ? nil : raw
    }

    @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
    private func requireURLCitation(in entries: some Sequence<Transcript.Entry>, text: String) throws {
      var foundSpan = false
      for case .data(let entry) in entries where entry.contentType == .remoteResponseCitations {
        for citation in try ResponseCitations(entry).citations {
          guard case .url = citation.kind else { continue }
          if citation.utf8StartIndex == nil, citation.utf8EndIndex == nil { continue }
          let validSpan = citation.range(in: text)?.isEmpty == false
          try #require(validSpan, "Invalid UTF-8 range in a URL citation")
          foundSpan = true
        }
      }
      #expect(foundSpan, "Expected at least one URL citation with a UTF-8 range")
    }

    // MARK: - OpenAI Responses

    @Test(
      "Live Responses web_search delivers HostedToolOutput and valid UTF-8 ResponseCitations",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled),
    )
    func liveResponsesWebSearchAndCitations() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let model = try OpenAILiveSmokeEnvironment.endpoint.responsesModel(
        id: OpenAILiveSmokeEnvironment.modelID,
        hostedTools: [.webSearch(.init(searchContextSize: .low, includesSources: true))],
      ) { $0.execution = execution }
      let session = LanguageModelSession(model: model)
      let response = try await session.respond(
        to: "Search swift.org and give a one-sentence summary with citation links.",
        options: GenerationOptions(maximumResponseTokens: 1024),
      )
      #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

      var searchOutputs: [HostedToolOutput] = []
      var citationEntries: [ResponseCitations] = []
      for entry in response.transcriptEntries {
        guard case .data(let dataEntry) = entry else { continue }
        if dataEntry.contentType == .remoteHostedToolOutput {
          searchOutputs.append(try HostedToolOutput(dataEntry))
        } else if dataEntry.contentType == .remoteResponseCitations {
          citationEntries.append(try ResponseCitations(dataEntry))
        }
      }
      #expect(!searchOutputs.isEmpty)
      #expect(!citationEntries.isEmpty)
      if let firstCit = citationEntries.first?.citations.first, firstCit.utf8Range != nil {
        #expect(firstCit.range(in: response.content) != nil)
      }
    }

    @Test(
      "Live Responses code_interpreter delivers HostedToolOutput(.codeExecution)",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled),
    )
    func liveResponsesCodeInterpreter() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let model = try OpenAILiveSmokeEnvironment.endpoint.responsesModel(
        id: OpenAILiveSmokeEnvironment.modelID,
        hostedTools: [.codeInterpreter(.init(container: .auto(memoryLimit: .oneGB), includesOutputs: true))],
      ) { $0.execution = execution }
      let response = try await LanguageModelSession(model: model).respond(
        to: "Use Python to compute 12345 * 67890 and print the exact integer.",
        options: GenerationOptions(maximumResponseTokens: 1024),
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.codeInterpreter)).requestMetadata,
      )
      let codeOutputs = try response.transcriptEntries.compactMap { entry -> HostedToolOutput.CodeExecution? in
        guard case .data(let d) = entry, d.contentType == .remoteHostedToolOutput else { return nil }
        let output = try HostedToolOutput(d)
        if case .codeExecution(let exec) = output.kind { return exec }
        return nil
      }
      #expect(!codeOutputs.isEmpty)
      #expect(
        response.content.contains("838102050") || (codeOutputs.first?.logs.joined().contains("838102050") == true))
    }

    @Test(
      "Live Responses hosted shell delivers paired HostedToolOutput(.shell)",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled),
    )
    func liveResponsesHostedShell() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let model = try OpenAILiveSmokeEnvironment.endpoint.responsesModel(
        id: OpenAILiveSmokeEnvironment.modelID,
        hostedTools: [.shell(.init(environment: .auto(memoryLimit: .oneGB)))],
      ) { $0.execution = execution }
      let response = try await LanguageModelSession(model: model).respond(
        to: "Run `echo rfm-shell-ok` in the shell and reply with the exact output.",
        options: GenerationOptions(maximumResponseTokens: 1024),
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.shell)).requestMetadata,
      )
      let shellOutputs = try response.transcriptEntries.compactMap { entry -> HostedToolOutput.Shell? in
        guard case .data(let d) = entry, d.contentType == .remoteHostedToolOutput else { return nil }
        let output = try HostedToolOutput(d)
        if case .shell(let shell) = output.kind { return shell }
        return nil
      }
      #expect(!shellOutputs.isEmpty)
      let hasPairedMarker = shellOutputs.contains { shell in
        !shell.commands.isEmpty && shell.outputs.contains { $0.stdout.contains("rfm-shell-ok") }
      }
      #expect(hasPairedMarker)
    }

    private func centerMaskPNG() throws -> Data {
      let context = try #require(
        CGContext(
          data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
      context.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
      context.clear(CGRect(x: 128, y: 128, width: 768, height: 768))
      let data = NSMutableData()
      let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
      CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
      try #require(CGImageDestinationFinalize(destination))
      return data as Data
    }

    @Test(
      "Live Responses image generation and stateless reuse with optional masked editing",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled),
    )
    func liveResponsesImageGenerationAndEdit() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let edit = ProcessInfo.processInfo.environment["RFM_LIVE_OPENAI_IMAGE_EDIT"] == "1"
      let endpoint = try OpenAILiveSmokeEnvironment.endpoint(transport: StatelessLiveTransport())
      let model = endpoint.responsesModel(
        id: OpenAILiveSmokeEnvironment.modelID,
        hostedTools: [
          .imageGeneration(.init(size: "1024x1024", quality: .low, outputFormat: .png, partialImages: 1))
        ],
      ) {
        $0.execution = execution
        if edit { $0.imageEncoding = .losslessPNG }
      }
      let session = LanguageModelSession(model: model)
      let first = try await session.respond(
        to: "Generate a simple minimalist red circle icon on a white background.",
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.imageGeneration)).requestMetadata,
      )

      #expect(first.usage.input.totalTokenCount > 0)
      let generated = try finalPNG(in: first.transcriptEntries)

      if edit {
        let controls = OpenAIResponsesModel.TurnControls(
          toolChoice: .hostedTool(.imageGeneration), imageGenerationMask: .pngData(try centerMaskPNG()),
        )
        let edited = try await session.respond(metadata: controls.requestMetadata) {
          "Replace the red circle in the center with a blue square. Keep the white background."
          Attachment(generated)
        }
        let result = try finalPNG(in: edited.transcriptEntries)
        if let action = result.action {
          let isEdit = action == "edit"
          #expect(isEdit, "Expected an image edit action")
        }
        let changed = result.data != generated.data
        #expect(changed, "The masked edit returned the original image")
        return
      }

      let described = try await session.respond(
        options: GenerationOptions(maximumResponseTokens: 1024),
        metadata: OpenAIResponsesModel.TurnControls(disabledHostedTools: [.imageGeneration]).requestMetadata,
      ) {
        "In five words or fewer, what shape and color is in this image?"
        Attachment(generated)
      }
      #expect(!described.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
    private func finalPNG(in entries: some Sequence<Transcript.Entry>) throws -> GeneratedImage {
      let images = try entries.compactMap { entry -> GeneratedImage? in
        guard case .data(let data) = entry, data.contentType.conforms(to: .image) else { return nil }
        return try GeneratedImage(data)
      }
      try #require(images.count == 1)
      let image = try #require(images.first)
      try #require(!image.isPartial)
      try #require(image.contentType == .png)
      try #require(image.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
      return image
    }

    @Test(
      "Live Responses accepts a synthetic tone as WAV or raw PCM",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled && envModel("RFM_LIVE_OPENAI_RESPONSES_AUDIO_MODEL") != nil),
      arguments: [ModelSupport.AudioInputFormat.wav, .linearPCM],
    )
    func liveResponsesAudioInput(format: ModelSupport.AudioInputFormat) async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let modelID = try #require(Self.envModel("RFM_LIVE_OPENAI_RESPONSES_AUDIO_MODEL"))
      let endpoint = try OpenAILiveSmokeEnvironment.endpoint(transport: StatelessLiveTransport())
      let model = endpoint.responsesModel(id: modelID) { $0.execution = execution }
      let rate = 16_000
      let samples = (0..<rate).map { i in
        Int16(8_000 * sin(2 * .pi * 440 * Double(i) / Double(rate))).littleEndian
      }
      let pcm = samples.withUnsafeBytes { Data($0) }
      let audio = GeneratedAudio(contentType: .remoteLinearPCM, data: pcm, sampleRate: rate)
      let attachment =
        format == .wav
        ? Attachment(data: try audio.wavData(), contentType: .wav)
        : Attachment(linearPCMData: pcm, sampleRate: rate)
      let response = try await LanguageModelSession(model: model).respond {
        "Classify the audio as speech, tone or silence. Reply with just one word."
        attachment
      }
      let answer = response.content.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
      let recognizedTone = answer.lowercased() == "tone"
      #expect(recognizedTone, "Expected the synthetic tone to be recognized")
    }

    // MARK: - OpenAI Chat Completions Audio & Search (opt-in model env overrides)

    @Test(
      "Live Chat Completions audio output round-trips into input_audio",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled && envModel("RFM_LIVE_OPENAI_AUDIO_MODEL") != nil),
    )
    func liveOpenAIAudioOutputAndInputRoundTrip() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let audioModelID = try #require(Self.envModel("RFM_LIVE_OPENAI_AUDIO_MODEL"))

      let endpoint = try OpenAILiveSmokeEnvironment.endpoint
      let speaker = endpoint.chatModel(id: audioModelID) {
        $0.execution = execution
        $0.audio = .init(voice: "alloy", format: .wav)
      }
      let spoken = try await LanguageModelSession(model: speaker).respond(
        to: "Say only these two words out loud: hello cedar",
        options: GenerationOptions(maximumResponseTokens: 256),
      )
      let generatedAudio = try #require(
        spoken.transcriptEntries.compactMap { entry -> GeneratedAudio? in
          guard case .data(let d) = entry, d.contentType.conforms(to: .audio) else { return nil }
          return try GeneratedAudio(d)
        }.first
      )
      #expect(generatedAudio.contentType == .wav)
      #expect(generatedAudio.data.prefix(4) == Data("RIFF".utf8))

      let chatListener = endpoint.chatModel(id: audioModelID) { $0.execution = execution }
      let chatHeard = try await LanguageModelSession(model: chatListener).respond {
        "Transcribe the exact words spoken in this audio clip."
        Attachment(generatedAudio)
      }
      let recognizedMarker = chatHeard.content.lowercased().contains("cedar")
      #expect(recognizedMarker, "WAV round-trip lost the spoken marker")
    }

    private struct StreamingChatTransport: HTTPTransport {
      func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let body = try TestJSON.parse(try #require(request.body))
        try #require(body["stream"] == .bool(true))
        try #require(body["audio"]?["format"] == .string("pcm16"))
        let response = try await HTTPTransports.shared.send(request)
        if (200..<300).contains(response.statusCode) {
          #expect(response.headers["Content-Type"]?.lowercased().hasPrefix("text/event-stream") == true)
        }
        return response
      }
    }

    @Test(
      "Live Chat PCM16 audio streams into one entry and a spoken transcript",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled && envModel("RFM_LIVE_OPENAI_PCM_MODEL") != nil),
    )
    func liveChatStreamingAudio() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let id = try #require(Self.envModel("RFM_LIVE_OPENAI_PCM_MODEL"))
      let endpoint = try OpenAILiveSmokeEnvironment.endpoint(transport: StreamingChatTransport())
      let model = endpoint.chatModel(id: id) { $0.execution = execution }
      let controls = OpenAIChatCompletionsModel.TurnControls(audio: .set(.init(voice: "alloy", format: .pcm16)))
      let spoken = try await LanguageModelSession(model: model).respond(
        to: "Say only these two words out loud: hello cedar",
        options: GenerationOptions(maximumResponseTokens: 256),
        metadata: controls.requestMetadata,
      )
      let clips = try spoken.transcriptEntries.compactMap { entry -> GeneratedAudio? in
        guard case .data(let data) = entry, data.contentType == .remoteLinearPCM else { return nil }
        return try GeneratedAudio(data)
      }
      try #require(clips.count == 1)
      let clip = try #require(clips.first)
      #expect(!clip.data.isEmpty && clip.data.count.isMultiple(of: 2))
      #expect(clip.bitsPerSample == 16)
      let transcript = try #require(clip.transcript)
      let recognizedMarker = transcript.lowercased().contains("cedar")
      let includesTranscript = spoken.content.contains(transcript)
      #expect(recognizedMarker, "PCM16 transcript lost the spoken marker")
      #expect(includesTranscript, "Response text did not include the spoken transcript")
    }

    @Test(
      "Live Chat Completions web_search_options delivers citations",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled && envModel("RFM_LIVE_OPENAI_SEARCH_MODEL") != nil),
    )
    func liveChatWebSearch() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let searchModelID = try #require(Self.envModel("RFM_LIVE_OPENAI_SEARCH_MODEL"))

      let model = try OpenAILiveSmokeEnvironment.endpoint.chatModel(id: searchModelID) {
        $0.execution = execution
        $0.webSearch = .init(searchContextSize: .low)
      }
      let response = try await LanguageModelSession(model: model).respond(
        to: "Search the web for the official Swift website. Cite the source inline in one sentence.",
        options: GenerationOptions(maximumResponseTokens: 256),
      )
      #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      try requireURLCitation(in: response.transcriptEntries, text: response.content)
    }

    // MARK: - Gemini Interactions

    @Test(
      "Live Gemini grounding delivers the requested tool result",
      .enabled(if: GeminiLiveSmokeEnv.isEnabled && envModel("RFM_LIVE_GEMINI_GROUNDING_MODEL") != nil),
      arguments: [GeminiInteractionsModel.HostedTool.googleSearch(), .urlContext, .googleMaps()],
    )
    func liveGeminiGrounding(tool: GeminiInteractionsModel.HostedTool) async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let id = try #require(Self.envModel("RFM_LIVE_GEMINI_GROUNDING_MODEL"))
      let prompt: String
      switch tool {
      case .googleSearch:
        prompt = "Use Google Search for the latest Swift release on swift.org. Cite the source inline."
      case .urlContext: prompt = "Use URL context to summarize https://www.swift.org/ in one sentence."
      case .googleMaps: prompt = "Use Google Maps to find the Eiffel Tower in Paris and give its address."
      default:
        Issue.record("Expected a grounding tool")
        return
      }
      let model = try Self.geminiEndpoint().interactionsModel(id: id, hostedTools: [tool]) {
        $0.execution = execution
        $0.thinkingSummaries = .none
        $0.maxContinuations = 0
      }
      let response = try await LanguageModelSession(model: model).respond(to: Prompt(prompt))
      var foundResult = false
      for case .data(let entry) in response.transcriptEntries where entry.contentType == .remoteHostedToolOutput {
        let output = try HostedToolOutput(entry)
        try #require(!output.isError)
        switch (tool, output.kind) {
        case (.googleSearch, .webSearch(let search)) where !search.sources.isEmpty: foundResult = true
        case (.urlContext, .urlContext(let context)) where !context.entries.isEmpty: foundResult = true
        case (.googleMaps, .googleMaps(let maps)) where !maps.places.isEmpty: foundResult = true
        default: break
        }
      }
      #expect(foundResult, "Expected a populated result for the selected grounding tool")
      if case .googleSearch = tool {
        try requireURLCitation(in: response.transcriptEntries, text: response.content)
      }
    }

    @Test(
      "Live Gemini pure-audio TTS streaming and inline WAV audio input round-trip",
      .enabled(if: GeminiLiveSmokeEnv.isEnabled),
    )
    func liveGeminiTTSAndAudioInput() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let endpoint = try Self.geminiEndpoint()
      let tts = endpoint.interactionsModel(
        id: Self.envModel("RFM_LIVE_GEMINI_TTS_MODEL") ?? "gemini-3.8-flash-lite-tts"
      ) {
        $0.execution = execution
        $0.maxContinuations = 2
        $0.responseFormats = [.audio]
        $0.speechConfig = .voices([.init(voice: "Kore", language: "en-US")])
      }
      let spoken = try await LanguageModelSession(model: tts).respond(to: "Say clearly: hello maple")
      let audioEntries = try spoken.transcriptEntries.compactMap { entry -> GeneratedAudio? in
        guard case .data(let d) = entry, d.contentType == .remoteLinearPCM || d.contentType.conforms(to: .audio) else {
          return nil
        }
        return try GeneratedAudio(d)
      }
      let audio = try #require(audioEntries.first)
      #expect(spoken.content == "")
      #expect(audio.contentType == .remoteLinearPCM)
      #expect(!audio.data.isEmpty)
      #expect(audio.sampleRate == 24_000)
      let wavBytes = try audio.wavData()
      #expect(wavBytes.prefix(4) == Data("RIFF".utf8))

      // Feed wrapped WAV back into Gemini audio understanding (`gemini-3.1-flash-lite`).
      let listener = endpoint.interactionsModel(
        id: Self.envModel("RFM_LIVE_GEMINI_LISTENER_MODEL") ?? "gemini-3.1-flash-lite"
      ) {
        $0.execution = execution
        $0.thinkingSummaries = .none
        $0.maxContinuations = 2
      }
      let heard = try await LanguageModelSession(model: listener).respond {
        "Transcribe the exact words spoken in this audio clip."
        Attachment(data: wavBytes, contentType: .wav)
      }
      #expect(heard.content.lowercased().contains("maple"))
    }

    @Test(
      "Live Gemini code_execution delivers HostedToolOutput",
      .enabled(if: GeminiLiveSmokeEnv.isEnabled),
    )
    func liveGeminiCodeExecution() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let model = try Self.geminiEndpoint().interactionsModel(
        id: Self.envModel("RFM_LIVE_GEMINI_LISTENER_MODEL") ?? "gemini-3.1-flash-lite",
        hostedTools: [.codeExecution],
      ) {
        $0.execution = execution
        $0.thinkingSummaries = .none
        $0.maxContinuations = 2
      }
      let response = try await LanguageModelSession(model: model).respond(
        to: "Use Python code execution to calculate 12345 * 67890 and tell me the result."
      )
      let codeOutputs = try response.transcriptEntries.compactMap { entry -> HostedToolOutput.CodeExecution? in
        guard case .data(let d) = entry, d.contentType == .remoteHostedToolOutput else { return nil }
        let output = try HostedToolOutput(d)
        if case .codeExecution(let exec) = output.kind { return exec }
        return nil
      }
      #expect(!codeOutputs.isEmpty)
      #expect(codeOutputs.first?.code?.isEmpty == false)
      #expect(codeOutputs.first?.logs.joined().contains("838102050") == true)
      #expect(response.content.contains("838102050") || response.content.contains("838,102,050"))
    }

    @Test(
      "Live Gemini native image generation and stateless store:false multi-turn edit",
      .enabled(if: GeminiLiveSmokeEnv.isEnabled && envModel("RFM_LIVE_GEMINI_IMAGE_MODEL") != nil),
    )
    func liveGeminiImageGenerationAndStatelessEdit() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let imageModelID = try #require(Self.envModel("RFM_LIVE_GEMINI_IMAGE_MODEL"))

      let model = try Self.geminiEndpoint().interactionsModel(id: imageModelID) {
        $0.execution = execution
        $0.thinkingSummaries = .none
        $0.maxContinuations = 2
        $0.responseFormats = [.text, .image(.init(aspectRatio: .ratio1x1, imageSize: .size512))]
      }
      let session = LanguageModelSession(model: model)
      let first = try await session.respond(to: "Draw a minimal blue square on a white background.")
      let images1 = try first.transcriptEntries.compactMap { entry -> GeneratedImage? in
        guard case .data(let d) = entry, d.contentType.conforms(to: .image) else { return nil }
        return try GeneratedImage(d)
      }
      let img1 = try #require(images1.first)
      #expect(!img1.data.isEmpty)

      let second = try await session.respond(to: "Change the blue square into a green triangle.")
      let images2 = try second.transcriptEntries.compactMap { entry -> GeneratedImage? in
        guard case .data(let d) = entry, d.contentType.conforms(to: .image) else { return nil }
        return try GeneratedImage(d)
      }
      let img2 = try #require(images2.first)
      #expect(!img2.data.isEmpty)
      let changed = img2.data != img1.data
      #expect(changed, "The follow-up returned the original image")
    }
  }
#endif
