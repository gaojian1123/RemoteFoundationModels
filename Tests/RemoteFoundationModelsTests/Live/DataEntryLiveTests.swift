#if canImport(FoundationModels, _version: 2.1.14)
  import Foundation
  import FoundationModels
  import RemoteFoundationModels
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

    // MARK: - OpenAI Responses

    @Test(
      "Live Responses web_search delivers HostedToolOutput and valid UTF-8 ResponseCitations",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled),
    )
    func liveResponsesWebSearchAndCitations() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let model = OpenAIResponsesModel(
        id: OpenAILiveSmokeEnvironment.modelID,
        endpoint: try OpenAILiveSmokeEnvironment.endpoint,
        hostedTools: [.webSearch(.init(searchContextSize: .low, includesSources: true))],
        options: .init(execution: execution),
      )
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

      let model = OpenAIResponsesModel(
        id: OpenAILiveSmokeEnvironment.modelID,
        endpoint: try OpenAILiveSmokeEnvironment.endpoint,
        hostedTools: [.codeInterpreter(.init(container: .auto(memoryLimit: .oneGB), includesOutputs: true))],
        options: .init(execution: execution),
      )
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

      let model = OpenAIResponsesModel(
        id: OpenAILiveSmokeEnvironment.modelID,
        endpoint: try OpenAILiveSmokeEnvironment.endpoint,
        hostedTools: [.shell(.init(environment: .auto(memoryLimit: .oneGB)))],
        options: .init(execution: execution),
      )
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

    @Test(
      "Live Responses progressive image_generation and stateless follow-up via Attachment(generatedImage)",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled),
    )
    func liveResponsesImageGenerationAndEdit() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let model = OpenAIResponsesModel(
        id: OpenAILiveSmokeEnvironment.modelID,
        endpoint: try OpenAILiveSmokeEnvironment.endpoint,
        hostedTools: [
          .imageGeneration(.init(size: "1024x1024", quality: .low, outputFormat: .png, partialImages: 1))
        ],
        options: .init(execution: execution),
      )
      let session = LanguageModelSession(model: model)
      let first = try await session.respond(
        to: "Generate a simple minimalist red circle icon on a white background.",
        metadata: OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.imageGeneration)).requestMetadata,
      )

      let firstImages = try first.transcriptEntries.compactMap { entry -> GeneratedImage? in
        guard case .data(let d) = entry, d.contentType.conforms(to: .image) else { return nil }
        return try GeneratedImage(d)
      }
      let generated = try #require(firstImages.first)
      #expect(generated.isPartial == false)
      #expect(generated.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))

      // Stateless follow-up reusing the generated image explicitly via Attachment(generated).
      let described = try await session.respond(
        options: GenerationOptions(maximumResponseTokens: 1024),
        metadata: OpenAIResponsesModel.TurnControls(disabledHostedTools: [.imageGeneration]).requestMetadata,
      ) {
        "In five words or fewer, what shape and color is in this image?"
        Attachment(generated)
      }
      #expect(!described.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
      let speaker = OpenAIChatCompletionsModel(
        id: audioModelID,
        endpoint: endpoint,
        options: .init(execution: execution, audio: .init(voice: "alloy", format: .wav)),
      )
      let spoken = try await LanguageModelSession(model: speaker).respond(
        to: "Say only these two words out loud: hello cedar",
        options: GenerationOptions(maximumResponseTokens: 256),
      )
      let generatedAudio = try #require(
        spoken.transcriptEntries.compactMap { entry -> GeneratedAudio? in
          guard case .data(let d) = entry, d.contentType.conforms(to: .audio) else { return nil }
          return try? GeneratedAudio(d)
        }.first
      )
      #expect(generatedAudio.contentType == .wav)
      #expect(generatedAudio.data.prefix(4) == Data("RIFF".utf8))

      let chatListener = OpenAIChatCompletionsModel(
        id: audioModelID, endpoint: endpoint, options: .init(execution: execution),
      )
      let chatHeard = try await LanguageModelSession(model: chatListener).respond {
        "Transcribe the exact words spoken in this audio clip."
        Attachment(generatedAudio)
      }
      #expect(chatHeard.content.lowercased().contains("cedar"))
    }

    @Test(
      "Live Chat Completions web_search_options delivers citations",
      .enabled(if: OpenAILiveSmokeEnvironment.isEnabled && envModel("RFM_LIVE_OPENAI_SEARCH_MODEL") != nil),
    )
    func liveChatWebSearch() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let searchModelID = try #require(Self.envModel("RFM_LIVE_OPENAI_SEARCH_MODEL"))

      let model = OpenAIChatCompletionsModel(
        id: searchModelID,
        endpoint: try OpenAILiveSmokeEnvironment.endpoint,
        options: .init(execution: execution, webSearch: .init(searchContextSize: .low)),
      )
      let response = try await LanguageModelSession(model: model).respond(
        to: "What is the official website URL for the Swift programming language? Answer in one sentence.",
        options: GenerationOptions(maximumResponseTokens: 256),
      )
      #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    // MARK: - Gemini Interactions

    @Test(
      "Live Gemini pure-audio TTS streaming and inline WAV audio input round-trip",
      .enabled(if: GeminiLiveSmokeEnv.isEnabled),
    )
    func liveGeminiTTSAndAudioInput() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }

      let endpoint = try Self.geminiEndpoint()
      let tts = GeminiInteractionsModel(
        id: Self.envModel("RFM_LIVE_GEMINI_TTS_MODEL") ?? "gemini-3.8-flash-lite-tts",
        endpoint: endpoint,
        options: .init(
          execution: execution,
          maxContinuations: 2,
          responseFormats: [.audio],
          speechConfig: .voices([.init(voice: "Kore", language: "en-US")]),
        ),
      )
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
      let listener = GeminiInteractionsModel(
        id: Self.envModel("RFM_LIVE_GEMINI_LISTENER_MODEL") ?? "gemini-3.1-flash-lite",
        endpoint: endpoint,
        options: .init(execution: execution, thinkingSummaries: .none, maxContinuations: 2),
      )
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

      let model = GeminiInteractionsModel(
        id: Self.envModel("RFM_LIVE_GEMINI_LISTENER_MODEL") ?? "gemini-3.1-flash-lite",
        endpoint: try Self.geminiEndpoint(),
        hostedTools: [.codeExecution],
        options: .init(
          execution: execution,
          thinkingSummaries: .none,
          maxContinuations: 2,
        ),
      )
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

      let model = GeminiInteractionsModel(
        id: imageModelID,
        endpoint: try Self.geminiEndpoint(),
        options: .init(
          execution: execution,
          thinkingSummaries: .none,
          maxContinuations: 2,
          responseFormats: [.text, .image(.init(aspectRatio: "1:1", imageSize: .size512))],
        ),
      )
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
      #expect(!images2.isEmpty)
    }
  }
#endif
