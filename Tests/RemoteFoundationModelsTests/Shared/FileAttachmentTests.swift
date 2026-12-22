import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Testing
import UniformTypeIdentifiers

@Suite("Prompt file attachments")
struct FileAttachmentTests {
  @Test("A labeled text attachment preserves UTF-8 and its position without requiring vision")
  func textInput() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let text = "  Café\n收据  \n"
    let data = Data(text.utf8)
    let transport = StubHTTPTransport([try .sseFixture(named: "openai-responses-basic-stream.sse")])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      support: .init(capabilities: []),
      options: .init(attachments: .init(image: nil, text: .init(maxTotalBytes: data.count))),
    )
    #expect(try await model.supportsDataAttachmentType(.plainText))
    let prompt = Prompt {
      "Read"
      Attachment(data: data, contentType: .plainText).label("  Notes  ")
      "Summarize"
    }
    try await LanguageModelSession(model: model).respond(to: prompt)
    let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
    let parts = try #require(body["input"]?[0]?["content"]?.arrayValue)
    #expect(parts.map { $0["text"]?.stringValue } == ["Read", "Notes", text, "Summarize"])
    #expect(parts.allSatisfy { $0["type"] == .string("input_text") })
  }

  @Test("Chat sends typed files as text and rejects Office documents before dispatch")
  func chatFiles() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let transport = StubHTTPTransport([try .sseFixture(named: "openai-chat-basic-stream.sse")])
    let model = OpenAIChatCompletionsModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(attachments: .init(image: nil, text: .default, document: .default)),
    )
    let markdown = try #require(UTType(filenameExtension: "md"))
    let log = try #require(UTType(filenameExtension: "log", conformingTo: .plainText))
    let delimited = try #require(UTType(filenameExtension: "rfm-delimited", conformingTo: .delimitedText))
    #expect(try await model.supportsDataAttachmentType(log))
    #expect(try await model.supportsDataAttachmentType(.geoJSON))
    #expect(try await model.supportsDataAttachmentType(delimited))
    #expect(try await model.supportsDataAttachmentType(.utf16ExternalPlainText) == false)
    let prompt = Prompt {
      Attachment(data: Data("# Report".utf8), contentType: markdown)
      Attachment(data: Data("a,b\n1,2".utf8), contentType: .commaSeparatedText)
      Attachment(data: Data("a\tb\n3\t4".utf8), contentType: .tabSeparatedText)
      Attachment(data: Data("a|b\n5|6".utf8), contentType: delimited)
      Attachment(data: Data(#"{"ok":true}"#.utf8), contentType: .json)
      Attachment(data: Data("let a = 42".utf8), contentType: .swiftSource)
      Attachment(data: Data("Done\n".utf8), contentType: log)
      Attachment(data: Data(#"{"type":"Point","coordinates":[0,0]}"#.utf8), contentType: .geoJSON)
    }
    try await LanguageModelSession(model: model).respond(to: prompt)
    let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
    let parts = try #require(body["messages"]?[0]?["content"]?.arrayValue)
    #expect(parts.allSatisfy { $0["type"] == .string("text") })
    #expect(
      parts.compactMap { $0["text"]?.stringValue } == [
        "# Report", "a,b\n1,2", "a\tb\n3\t4", "a|b\n5|6",
        #"{"ok":true}"#, "let a = 42", "Done\n", #"{"type":"Point","coordinates":[0,0]}"#,
      ])

    let docx = try #require(UTType(filenameExtension: "docx"))
    let bytes = try Fixtures.loadData(named: "attachment.docx")
    #expect(try await model.supportsDataAttachmentType(docx) == false)
    do {
      try await LanguageModelSession(model: model).respond {
        Attachment(data: bytes, contentType: docx)
      }
      Issue.record("Chat must not send Office documents")
    } catch LanguageModelError.unsupportedTranscriptContent {
      #expect(transport.recordedRequests.count == 1)
    }
  }

  @Test("Responses and Interactions retain local documents and count their bytes separately from PDFs")
  func inlineDocument() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let bytes = try Fixtures.loadData(named: "attachment.docx")
    let mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    let text = "Reference"
    let docx = try #require(UTType(filenameExtension: "docx"))
    let support = ModelSupport(capabilities: [], dataAttachmentTypes: [.plainText, docx, .pdf])
    let budget = FileAttachmentOptions(maxTotalBytes: bytes.count)
    let attachments = AttachmentPolicy(
      image: nil, pdf: budget, text: .init(maxTotalBytes: text.utf8.count), document: budget,
    )
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
      try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let responses = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      support: support, options: .init(attachments: attachments),
    )
    let gemini = GeminiInteractionsModel(
      id: "test", endpoint: .gemini(authentication: .none, transport: transport),
      support: support, options: .init(attachments: attachments),
    )
    let prompt: Prompt
    do {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).docx")
      try bytes.write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      prompt = try Prompt {
        Attachment(data: Data(text.utf8), contentType: .plainText)
        try Attachment(fileURL: url).label("  Invoice  ")
        Attachment(data: Data("%PDF-1.7".utf8), contentType: .pdf)
        "Extract"
      }
    }
    try await LanguageModelSession(model: responses).respond(to: prompt)
    try await LanguageModelSession(model: gemini).respond(to: prompt)
    let requests = transport.recordedRequests
    try #require(requests.count == 2)
    for (index, request) in requests.enumerated() {
      let body = try TestJSON.parse(try #require(request.body))
      let parts = try #require(body["input"]?[0]?["content"]?.arrayValue)
      try #require(parts.count == 5)
      #expect(parts.compactMap { $0["text"]?.stringValue } == [text, "Invoice", "Extract"])
      if index == 0 {
        #expect(parts[2]["type"] == .string("input_file"))
        #expect(parts[2]["filename"] == .string("document.docx"))
        #expect(parts[2]["file_data"] == .string("data:\(mime);base64,\(bytes.base64EncodedString())"))
        #expect(parts[3]["filename"] == .string("document.pdf"))
      } else {
        #expect(parts[2]["type"] == .string("document"))
        #expect(parts[2]["mime_type"] == .string(mime))
        #expect(parts[2]["data"] == .string(bytes.base64EncodedString()))
        #expect(parts[3]["mime_type"] == .string("application/pdf"))
      }
    }
  }

  @Test("Remote URLs, directories, and missing files fail while building the prompt")
  func invalidFileURLs() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let transport = StubHTTPTransport()
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(attachments: .init(document: .default)),
    )
    let remote = try #require(URL(string: "https://example.invalid/report.docx"))
    let remoteFile = try #require(URL(string: "file://example.invalid/report.docx"))
    let directory = FileManager.default.temporaryDirectory
    var components = try #require(
      URLComponents(url: directory.appendingPathComponent("\(UUID().uuidString).docx"), resolvingAgainstBaseURL: true)
    )
    components.query = "private-query"
    components.fragment = "private-fragment"
    let missing = try #require(components.url)
    for url in [remote, remoteFile, directory, missing] {
      do {
        try await LanguageModelSession(model: model).respond {
          try Attachment(fileURL: url)
        }
        Issue.record("Expected the attachment initializer to reject the URL")
      } catch let error as CocoaError {
        if url == remote || url == remoteFile {
          #expect(error.code == .fileReadUnsupportedScheme)
        } else if url == missing {
          #expect(!String(describing: (error as NSError).userInfo).contains("private-"))
        }
      }
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Files cannot enter the prompt through instructions, assistant history, or a tool result")
  func promptOnly() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let transport = StubHTTPTransport()
    let model = OpenAIResponsesModel(
      id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      options: .init(attachments: .init(text: .default, document: .default)),
    )
    let files: [Transcript.DataAttachment] = [
      .init(contentType: .plainText, content: Data("notes".utf8)),
      .init(
        contentType: try #require(UTType(filenameExtension: "docx")),
        content: try Fixtures.loadData(named: "attachment.docx"),
      ),
    ]
    let user = Transcript.Entry.prompt(.init(segments: [.text(.init(content: "Fetch"))]))
    let call = Transcript.ToolCall(id: "1", toolName: "fetch", arguments: try GeneratedContent(json: "{}"))
    for file in files {
      let segment = Transcript.Segment.attachment(.init(content: .data(file)))
      let histories: [[Transcript.Entry]] = [
        [.instructions(.init(segments: [segment], toolDefinitions: []))],
        [user, .response(.init(segments: [segment]))],
        [user, .toolCalls(.init([call])), .toolOutput(.init(id: "1", toolName: "fetch", segments: [segment]))],
      ]
      for entries in histories {
        let session = LanguageModelSession(model: model, transcript: Transcript(entries: entries))
        do {
          try await session.respond(to: "Continue")
          Issue.record("Expected non-prompt file rejection")
        } catch LanguageModelError.unsupportedTranscriptContent(let details) {
          #expect(details.unsupportedContent.count == 1)
        }
      }
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Document opt-in follows the wire protocol and does not authorize PDFs or text files")
  func documentTypes() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let endpoint = RemoteEndpoint.openAI(authentication: .none)
    let policy = AttachmentPolicy(image: nil, document: .default)
    let chat = OpenAIChatCompletionsModel(id: "test", endpoint: endpoint, options: .init(attachments: policy))
    let responses = OpenAIResponsesModel(id: "test", endpoint: endpoint, options: .init(attachments: policy))
    let gemini = GeminiInteractionsModel(
      id: "test", endpoint: .gemini(authentication: .none), options: .init(attachments: policy),
    )
    for ext in ["doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt"] {
      let type = try #require(UTType(filenameExtension: ext))
      #expect(try await responses.supportsDataAttachmentType(type))
      #expect(try await gemini.supportsDataAttachmentType(type))
      #expect(try await chat.supportsDataAttachmentType(type) == false)
    }
    for ext in ["ods", "odp", "dotx"] {
      let type = try #require(UTType(filenameExtension: ext))
      #expect(try await gemini.supportsDataAttachmentType(type))
      #expect(try await responses.supportsDataAttachmentType(type) == false)
    }
    for type in [UTType.pdf, .plainText, .delimitedText, .commaSeparatedText, .zip, .data] {
      #expect(try await responses.supportsDataAttachmentType(type) == false)
      #expect(try await gemini.supportsDataAttachmentType(type) == false)
    }
  }

  @Test("An exact input allowlist narrows, but cannot expand, adapter and application support")
  func exactDataAttachmentTypes() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let docx = try #require(UTType(filenameExtension: "docx"))
    let xlsx = try #require(UTType(filenameExtension: "xlsx"))
    let support = ModelSupport(dataAttachmentTypes: [.image, .png, .json, .delimitedText, .pdf, docx, .zip])
    let policy = AttachmentPolicy(text: .default, document: .default)
    let endpoint = RemoteEndpoint.openAI(authentication: .none)
    let chat = OpenAIChatCompletionsModel(
      id: "test", endpoint: endpoint, support: support, options: .init(attachments: policy),
    )
    let responses = OpenAIResponsesModel(
      id: "test", endpoint: endpoint, support: support, options: .init(attachments: policy),
    )
    let gemini = GeminiInteractionsModel(
      id: "test", endpoint: .gemini(authentication: .none), support: support, options: .init(attachments: policy),
    )
    let models: [any LanguageModel] = [chat, responses, gemini]
    for model in models {
      #expect(try await model.supportsDataAttachmentType(.png))
      #expect(try await model.supportsDataAttachmentType(.json))
      #expect(try await model.supportsDataAttachmentType(.delimitedText))
      for denied in [UTType.jpeg, .plainText, .geoJSON, .commaSeparatedText, .pdf, xlsx, .zip] {
        #expect(try await model.supportsDataAttachmentType(denied) == false)
      }
    }
    #expect(try await chat.supportsDataAttachmentType(docx) == false)
    #expect(try await responses.supportsDataAttachmentType(docx))
    #expect(try await gemini.supportsDataAttachmentType(docx))
  }

  @Test("A more permissive runtime model cannot override the executor's data type restrictions")
  func executorAttachmentSupport() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let transport = StubHTTPTransport()
    let auth = RemoteAuthentication.apiKey {
      Issue.record("The executor must reject the file before resolving credentials")
      throw CancellationError()
    }
    let openAI = RemoteEndpoint.openAI(authentication: auth, transport: transport)
    let gemini = RemoteEndpoint.gemini(authentication: auth, transport: transport)
    let support = ModelSupport(dataAttachmentTypes: [.text])
    let policy = AttachmentPolicy(text: .default)
    let file = Transcript.DataAttachment(contentType: .plainText, content: Data("Note".utf8))
    let request = LanguageModelExecutorGenerationRequest(
      id: UUID(),
      transcript: Transcript(entries: [.prompt(.init(segments: [.attachment(.init(content: .data(file)))]))]),
      enabledTools: [], schema: nil, generationOptions: .init(), contextOptions: .init(), metadata: [:],
    )

    func check<M: LanguageModel>(_ configured: M, runtime: M) async throws {
      #expect(configured.executorConfiguration != runtime.executorConfiguration)
      #expect(try await configured.supportsDataAttachmentType(.plainText) == false)
      #expect(try await runtime.supportsDataAttachmentType(.plainText))
      let executor = try M.Executor(configuration: configured.executorConfiguration)
      do {
        try await executor.respond(to: request, model: runtime, streamingInto: .init())
        Issue.record("Expected a data attachment rejection")
      } catch LanguageModelError.unsupportedTranscriptContent(let details) {
        #expect(details.unsupportedContent.count == 1)
      }
    }
    try await check(
      OpenAIChatCompletionsModel(id: "test", endpoint: openAI, support: support, options: .init(attachments: policy)),
      runtime: .init(id: "test", endpoint: openAI, options: .init(attachments: policy)),
    )
    try await check(
      OpenAIResponsesModel(id: "test", endpoint: openAI, support: support, options: .init(attachments: policy)),
      runtime: .init(id: "test", endpoint: openAI, options: .init(attachments: policy)),
    )
    try await check(
      GeminiInteractionsModel(id: "test", endpoint: gemini, support: support, options: .init(attachments: policy)),
      runtime: .init(id: "test", endpoint: gemini, options: .init(attachments: policy)),
    )
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Disabled, malformed, and over-budget prompt files never reach the transport")
  func rejectsInvalidFiles() async throws {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let transport = StubHTTPTransport()
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let text = Transcript.DataAttachment(contentType: .plainText, content: Data("表".utf8))
    let docx = try #require(UTType(filenameExtension: "docx"))
    let bytes = try Fixtures.loadData(named: "attachment.docx")
    let word = Transcript.DataAttachment(contentType: docx, content: bytes)
    let policy = AttachmentPolicy(
      text: .init(maxTotalBytes: 5), document: .init(maxTotalBytes: 2 * bytes.count - 1),
    )
    let model = OpenAIResponsesModel(id: "test", endpoint: endpoint, options: .init(attachments: policy))
    #expect(try await model.supportsDataAttachmentType(.utf16PlainText) == false)

    func reject(_ file: Transcript.DataAttachment, policy: AttachmentPolicy, replay: Bool = false) async throws {
      let model = OpenAIResponsesModel(id: "test", endpoint: endpoint, options: .init(attachments: policy))
      let history: [Transcript.Entry] =
        replay
        ? [
          .prompt(.init(segments: [.attachment(.init(content: .data(file)))])),
          .response(.init(segments: [.text(.init(content: "OK"))])),
        ] : []
      let session = LanguageModelSession(model: model, transcript: Transcript(entries: history))
      do {
        try await session.respond { Attachment(PromptFile(file)) }
        Issue.record("Expected unsupportedTranscriptContent for \(file.contentType)")
      } catch LanguageModelError.unsupportedTranscriptContent(let details) {
        #expect(details.unsupportedContent.count == 1)
      }
    }
    for file in [text, word] {
      try await reject(file, policy: .default)
      try await reject(file, policy: .disabled)
      try await reject(file, policy: policy, replay: true)
    }
    for data in [Data(), Data([0xFF]), Data([0x61, 0, 0x62])] {
      try await reject(.init(contentType: .plainText, content: data), policy: policy)
    }
    try await reject(.init(contentType: docx, content: Data("Not a document".utf8)), policy: policy)
    try await reject(.init(contentType: .zip, content: bytes), policy: policy)
    #expect(transport.recordedRequests.isEmpty)
  }
}
