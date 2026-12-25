#if canImport(FoundationModels, _version: 2.1.14)
  import Foundation
  import FoundationModels
  import RemoteFoundationModels
  import RemoteFoundationModelsTestSupport
  import Testing
  import UniformTypeIdentifiers

  @Suite("Live prompt file inputs", .tags(.liveNetwork), .serialized)
  struct FileAttachmentLiveTests {
    private let execution = ExecutionPolicy(retryPolicy: .disabled)

    @Test("Chat Completions reads a text file", .enabled(if: OpenAILiveSmokeEnvironment.isEnabled))
    func chatText() async throws {
      let model = OpenAIChatCompletionsModel(
        id: OpenAILiveSmokeEnvironment.modelID, endpoint: try OpenAILiveSmokeEnvironment.endpoint,
        options: .init(execution: execution),
      )
      try await readReferences(model: model, includeDocument: false)
    }

    @Test("Responses reads text and DOCX files", .enabled(if: OpenAILiveSmokeEnvironment.isEnabled))
    func responsesFiles() async throws {
      let model = OpenAIResponsesModel(
        id: OpenAILiveSmokeEnvironment.modelID, endpoint: try OpenAILiveSmokeEnvironment.endpoint,
        options: .init(execution: execution),
      )
      try await readReferences(model: model, includeDocument: true)
    }

    @Test("Gemini Interactions reads text and DOCX files", .enabled(if: GeminiLiveSmokeEnv.isEnabled))
    func geminiFiles() async throws {
      let model = GeminiInteractionsModel(
        id: GeminiLiveSmokeEnv.modelID,
        endpoint: try .gemini(
          baseURL: GeminiLiveSmokeEnv.baseURL, authentication: .apiKey(GeminiLiveSmokeEnv.apiKey),
          transport: StatelessLiveTransport(),
        ),
        options: .init(execution: execution, thinkingSummaries: .none, maxContinuations: 0),
      )
      try await readReferences(model: model, includeDocument: true)
    }

    private func readReferences(model: some LanguageModel, includeDocument: Bool) async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let prompt = try Prompt {
        "Return only the reference codes in the supplied text and any attached document, separated by spaces."
        Attachment(data: Data("Text reference: COAST4826".utf8), contentType: .plainText)
        if includeDocument {
          Attachment(
            data: try Fixtures.loadData(named: "attachment.docx"),
            contentType: try #require(UTType(filenameExtension: "docx")),
          )
        }
      }
      let response = try await LanguageModelSession(model: model).respond(
        to: prompt, options: GenerationOptions(maximumResponseTokens: 1024),
      )
      #expect(response.content.contains("COAST4826"))
      if includeDocument { #expect(response.content.contains("LILAC8317")) }
    }
  }
#endif
