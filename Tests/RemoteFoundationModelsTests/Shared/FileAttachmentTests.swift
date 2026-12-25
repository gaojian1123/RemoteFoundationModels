#if canImport(FoundationModels, _version: 2.1.14)
  import Foundation
  import FoundationModels
  import RemoteFoundationModels
  import RemoteFoundationModelsTestSupport
  import Testing
  import UniformTypeIdentifiers

  @Suite("File inputs in prompts and tool results")
  struct FileAttachmentTests {
    @Test("A labeled text attachment preserves UTF-8 and its position without requiring vision")
    func textInput() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let text = "  Café\n收据  \n"
      let data = Data(text.utf8)
      let transport = StubHTTPTransport([try .sseFixture(named: "openai-responses-basic-stream.sse")])
      let model = OpenAIResponsesModel(
        id: "test", endpoint: .openAI(authentication: .none, transport: transport),
        support: .init(capabilities: [], fileInputs: [.utf8Text]),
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

    @Test("Chat sends UTF-8 files as text and a declared DOCX as an inline file")
    func chatFiles() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let transport = StubHTTPTransport([try .sseFixture(named: "openai-chat-basic-stream.sse")])
      var support = ModelSupport.openAIChatCompletions
      support.fileInputs.insert(.document(.docx))
      let model = OpenAIChatCompletionsModel(
        id: "test", endpoint: .openAI(authentication: .none, transport: transport), support: support,
      )
      let markdown = try #require(UTType(filenameExtension: "md"))
      let log = try #require(UTType(filenameExtension: "log", conformingTo: .plainText))
      let delimited = try #require(UTType(filenameExtension: "rfm-delimited", conformingTo: .delimitedText))
      let docx = try #require(UTType(filenameExtension: "docx"))
      let bytes = try Fixtures.loadData(named: "attachment.docx")
      #expect(try await model.supportsDataAttachmentType(log))
      #expect(try await model.supportsDataAttachmentType(.geoJSON))
      #expect(try await model.supportsDataAttachmentType(delimited))
      #expect(try await model.supportsDataAttachmentType(docx))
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
        Attachment(data: bytes, contentType: docx)
      }
      try await LanguageModelSession(model: model).respond(to: prompt)
      let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
      let parts = try #require(body["messages"]?[0]?["content"]?.arrayValue)
      #expect(parts.dropLast().allSatisfy { $0["type"] == .string("text") })
      #expect(
        parts.compactMap { $0["text"]?.stringValue } == [
          "# Report", "a,b\n1,2", "a\tb\n3\t4", "a|b\n5|6",
          #"{"ok":true}"#, "let a = 42", "Done\n", #"{"type":"Point","coordinates":[0,0]}"#,
        ])

      let mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
      #expect(parts.last?["type"] == .string("file"))
      #expect(parts.last?["file"]?["filename"] == .string("document.docx"))
      #expect(parts.last?["file"]?["file_data"] == .string("data:\(mime);base64,\(bytes.base64EncodedString())"))
    }

    @Test("Responses sends a declared ODS and propagates the server's rejection without a fallback")
    func rejectedDocument() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let transport = StubHTTPTransport([
        .json(statusCode: 400, body: #"{"error":{"code":"unsupported_file_type"}}"#)
      ])
      let model = OpenAIResponsesModel(
        id: "test", endpoint: .openAI(authentication: .none, transport: transport),
        support: .init(fileInputs: [.document(.ods)]),
      )
      let type = try #require(UTType(filenameExtension: "ods"))
      let bytes = Data([0x50, 0x4B, 0x03, 0x04])
      #expect(try await model.supportsDataAttachmentType(type))
      do {
        try await LanguageModelSession(model: model).respond {
          Attachment(data: bytes, contentType: type)
        }
        Issue.record("Expected the endpoint's file error")
      } catch let error as RemoteModelError {
        #expect(error.statusCode == 400)
        #expect(error.providerCode == "unsupported_file_type")
      }
      try #require(transport.recordedRequests.count == 1)
      let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
      let file = try #require(body["input"]?[0]?["content"]?[0])
      #expect(file["type"] == .string("input_file"))
      #expect(file["filename"] == .string("document.ods"))
      let mime = "application/vnd.oasis.opendocument.spreadsheet"
      #expect(file["file_data"] == .string("data:\(mime);base64,\(bytes.base64EncodedString())"))
    }

    @Test("Responses and Interactions send DOCX, text and PDFs in order with their default support")
    func inlineDocument() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let bytes = try Fixtures.loadData(named: "attachment.docx")
      let mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
      let text = "Reference"
      let transport = StubHTTPTransport([
        try .sseFixture(named: "openai-responses-basic-stream.sse"),
        try .sseFixture(named: "gemini-text-streaming.sse"),
      ])
      let responses = OpenAIResponsesModel(
        id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      )
      let gemini = GeminiInteractionsModel(
        id: "test", endpoint: .gemini(authentication: .none, transport: transport),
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
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let transport = StubHTTPTransport()
      let model = OpenAIResponsesModel(
        id: "test", endpoint: .openAI(authentication: .none, transport: transport),
        support: .init(fileInputs: [.document(.docx)]),
      )
      let remote = try #require(URL(string: "https://example.invalid/report.docx"))
      let remoteFile = try #require(URL(string: "file://example.invalid/report.docx"))
      let directory = FileManager.default.temporaryDirectory
      var components = try #require(
        URLComponents(
          url: directory.appendingPathComponent("\(UUID().uuidString).docx"),
          resolvingAgainstBaseURL: true,
        )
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

    @Test("Instructions, assistant responses and reasoning cannot contain file segments")
    func invalidRoles() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let transport = StubHTTPTransport()
      let model = OpenAIResponsesModel(
        id: "test", endpoint: .openAI(authentication: .none, transport: transport),
        support: .init(fileInputs: [.utf8Text, .document(.docx)]),
        options: .init(reasoningScope: .allTurns),
      )
      let files: [Transcript.DataAttachment] = [
        .init(contentType: .plainText, content: Data("notes".utf8)),
        .init(
          contentType: try #require(UTType(filenameExtension: "docx")),
          content: try Fixtures.loadData(named: "attachment.docx"),
        ),
      ]
      let user = Transcript.Entry.prompt(.init(segments: [.text(.init(content: "Fetch"))]))
      for file in files {
        let segment = Transcript.Segment.attachment(.init(content: .data(file)))
        let histories: [[Transcript.Entry]] = [
          [.instructions(.init(segments: [segment], toolDefinitions: []))],
          [user, .response(.init(segments: [segment]))],
          [user, .reasoning(.init(segments: [segment]))],
        ]
        for entries in histories {
          let session = LanguageModelSession(model: model, transcript: Transcript(entries: entries))
          do {
            try await session.respond(to: "Continue")
            Issue.record("Expected unsupported file location")
          } catch LanguageModelError.unsupportedTranscriptContent(let details) {
            #expect(details.unsupportedContent.count == 1)
          }
        }
      }
      #expect(transport.recordedRequests.isEmpty)
    }

    private func toolHistory(_ segments: [Transcript.Segment]) throws -> Transcript {
      let call = Transcript.ToolCall(id: "call-1", toolName: "fetch", arguments: try GeneratedContent(json: "{}"))
      return Transcript(entries: [
        .prompt(.init(segments: [.text(.init(content: "Fetch"))])),
        .toolCalls(.init([call])),
        .toolOutput(.init(id: call.id, toolName: call.toolName, segments: segments)),
      ])
    }

    @Test("Chat tool messages accept text files but reject images and PDFs before authentication")
    func chatToolInputs() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let transport = StubHTTPTransport([try .sseFixture(named: "openai-chat-basic-stream.sse")])
      let model = OpenAIChatCompletionsModel(
        id: "test", endpoint: .openAI(authentication: .none, transport: transport),
      )
      let text = Transcript.DataAttachment(contentType: .plainText, content: Data("Hello".utf8))
      let history = try toolHistory([.attachment(.init(content: .data(text), label: " Note "))])
      try await LanguageModelSession(model: model, transcript: history).respond(to: "Continue")
      let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
      let result = try #require(body["messages"]?.arrayValue?.first { $0["role"] == .string("tool") })
      #expect(result["tool_call_id"] == .string("call-1"))
      #expect(result["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue } == ["Note", "Hello"])

      let endpoint = RemoteEndpoint.openAI(
        authentication: .apiKey {
          Issue.record("A rejected tool result must not request credentials")
          throw CancellationError()
        }, transport: transport,
      )
      let restricted = OpenAIChatCompletionsModel(id: "test", endpoint: endpoint)
      for (type, bytes) in [(UTType.pdf, Data("%PDF-1.7".utf8)), (.png, Data())] {
        #expect(try await restricted.supportsDataAttachmentType(type))
        let media = Transcript.DataAttachment(contentType: type, content: bytes)
        let mixed = try toolHistory([.text(.init(content: "Report")), .attachment(.init(content: .data(media)))])
        do {
          try await LanguageModelSession(model: restricted, transcript: mixed).respond(to: "Continue")
          Issue.record("Chat tool results must not contain media")
        } catch LanguageModelError.unsupportedTranscriptContent(let details) {
          guard case .toolOutput = details.unsupportedContent.first else {
            Issue.record("Expected the rejected tool output")
            return
          }
        }
      }
      #expect(transport.recordedRequests.count == 1)
    }

    @Test("Responses and Interactions encode paired tool files in place with the original call ID")
    func multimodalToolInputs() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let pdf = Data("%PDF-1.7\nreport".utf8)
      let docx = try Fixtures.loadData(named: "attachment.docx")
      let docxType = try #require(UTType(filenameExtension: "docx"))
      let note = Transcript.DataAttachment(contentType: .plainText, content: Data("  Hello\n".utf8))
      let history = try toolHistory([
        .attachment(.init(content: .data(note))),
        .attachment(.init(content: .data(.init(contentType: .pdf, content: pdf)), label: " Report ")),
        .attachment(.init(content: .data(.init(contentType: docxType, content: docx)))),
      ])
      let transport = StubHTTPTransport([
        try .sseFixture(named: "openai-responses-basic-stream.sse"),
        try .sseFixture(named: "gemini-text-streaming.sse"),
      ])
      let support = ModelSupport(
        capabilities: [.toolCalling],
        fileInputs: [.utf8Text, .document(.pdf), .document(.docx)],
      )
      let responses = OpenAIResponsesModel(
        id: "test", endpoint: .openAI(authentication: .none, transport: transport), support: support,
      )
      let gemini = GeminiInteractionsModel(
        id: "test", endpoint: .gemini(authentication: .none, transport: transport), support: support,
      )
      try await LanguageModelSession(model: responses, transcript: history).respond(to: "Continue")
      try await LanguageModelSession(model: gemini, transcript: history).respond(to: "Continue")
      let requests = transport.recordedRequests
      try #require(requests.count == 2)
      for (index, request) in requests.enumerated() {
        let body = try TestJSON.parse(try #require(request.body))
        let resultType = index == 0 ? "function_call_output" : "function_result"
        let result = try #require(body["input"]?.arrayValue?.first { $0["type"] == .string(resultType) })
        #expect(result["call_id"] == .string("call-1"))
        let parts = try #require(result[index == 0 ? "output" : "result"]?.arrayValue)
        try #require(parts.count == 4)
        #expect(parts[0]["text"] == .string("  Hello\n"))
        #expect(parts[1]["text"] == .string("Report"))
        if index == 0 {
          #expect(parts[2]["type"] == .string("input_file"))
          #expect(parts[2]["file_data"] == .string("data:application/pdf;base64,\(pdf.base64EncodedString())"))
          #expect(parts[3]["filename"] == .string("document.docx"))
        } else {
          #expect(result["name"] == .string("fetch"))
          #expect(parts[2]["type"] == .string("document"))
          #expect(parts[2]["mime_type"] == .string("application/pdf"))
          #expect(parts[2]["data"] == .string(pdf.base64EncodedString()))
          #expect(parts[3]["data"] == .string(docx.base64EncodedString()))
        }
      }
    }

    @Test("All adapters recognize the same declared document formats without enabling undeclared inputs")
    func documentTypes() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let endpoint = RemoteEndpoint.openAI(authentication: .none)
      let formats: [ModelSupport.DocumentFormat] = [.doc, .docx, .dotx, .xls, .xlsx, .ppt, .pptx, .odt, .ods, .odp]
      let support = ModelSupport(fileInputs: Set(formats.map { .document($0) }))
      let models: [any LanguageModel] = [
        OpenAIChatCompletionsModel(id: "test", endpoint: endpoint, support: support),
        OpenAIResponsesModel(id: "test", endpoint: endpoint, support: support),
        GeminiInteractionsModel(id: "test", endpoint: .gemini(authentication: .none), support: support),
      ]
      for model in models {
        for format in formats {
          let type = try #require(UTType(filenameExtension: format.rawValue))
          #expect(try await model.supportsDataAttachmentType(type))
        }
        for type in [UTType.pdf, .plainText, .delimitedText, .commaSeparatedText, .zip, .data] {
          #expect(try await model.supportsDataAttachmentType(type) == false)
        }
      }
    }

    @Test("One text declaration covers supported UTF-8 types without enabling other documents or filtering images")
    func declaredFileInputs() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let docx = try #require(UTType(filenameExtension: "docx"))
      let xlsx = try #require(UTType(filenameExtension: "xlsx"))
      let support = ModelSupport(fileInputs: [.utf8Text, .document(.pdf), .document(.docx)])
      let endpoint = RemoteEndpoint.openAI(authentication: .none)
      let models: [any LanguageModel] = [
        OpenAIChatCompletionsModel(id: "test", endpoint: endpoint, support: support),
        OpenAIResponsesModel(id: "test", endpoint: endpoint, support: support),
        GeminiInteractionsModel(id: "test", endpoint: .gemini(authentication: .none), support: support),
      ]
      for model in models {
        for type in [UTType.png, .jpeg, .plainText, .json, .geoJSON, .delimitedText, .commaSeparatedText, .pdf, docx] {
          #expect(try await model.supportsDataAttachmentType(type))
        }
        for denied in [UTType.utf16PlainText, xlsx, .zip, .data] {
          #expect(try await model.supportsDataAttachmentType(denied) == false)
        }
      }
    }

    @Test("A more permissive runtime model cannot override the executor's file inputs")
    func executorAttachmentSupport() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let transport = StubHTTPTransport()
      let auth = RemoteAuthentication.apiKey {
        Issue.record("The executor must reject the file before resolving credentials")
        throw CancellationError()
      }
      let openAI = RemoteEndpoint.openAI(authentication: auth, transport: transport)
      let gemini = RemoteEndpoint.gemini(authentication: auth, transport: transport)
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
        OpenAIChatCompletionsModel(id: "test", endpoint: openAI, support: .init(fileInputs: [])),
        runtime: .init(id: "test", endpoint: openAI),
      )
      try await check(
        OpenAIResponsesModel(id: "test", endpoint: openAI, support: .default),
        runtime: .init(id: "test", endpoint: openAI),
      )
      try await check(
        GeminiInteractionsModel(id: "test", endpoint: gemini, support: ModelSupport()),
        runtime: .init(id: "test", endpoint: gemini),
      )
      #expect(transport.recordedRequests.isEmpty)
    }

    @Test("Undeclared and malformed files in prompts or history never reach the transport")
    func rejectsInvalidFiles() async throws {
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let transport = StubHTTPTransport()
      let auth = RemoteAuthentication.apiKey {
        Issue.record("Invalid files must fail before authentication")
        throw CancellationError()
      }
      let endpoint = RemoteEndpoint.openAI(authentication: auth, transport: transport)
      let native = RemoteEndpoint.gemini(authentication: auth, transport: transport)
      let text = Transcript.DataAttachment(contentType: .plainText, content: Data("表".utf8))
      let pdf = Transcript.DataAttachment(contentType: .pdf, content: Data("%PDF-1.7".utf8))
      let docx = try #require(UTType(filenameExtension: "docx"))
      let bytes = try Fixtures.loadData(named: "attachment.docx")
      let word = Transcript.DataAttachment(contentType: docx, content: bytes)
      let declared = ModelSupport(fileInputs: [.utf8Text, .document(.pdf), .document(.docx)])

      func reject(_ file: Transcript.DataAttachment, support: ModelSupport, replay: Bool = false) async throws {
        let models: [any LanguageModel] = [
          OpenAIChatCompletionsModel(id: "test", endpoint: endpoint, support: support),
          OpenAIResponsesModel(id: "test", endpoint: endpoint, support: support),
          GeminiInteractionsModel(id: "test", endpoint: native, support: support),
        ]
        for model in models {
          do {
            if replay {
              let history = Transcript(entries: [
                .prompt(.init(segments: [.attachment(.init(content: .data(file)))])),
                .response(.init(segments: [.text(.init(content: "OK"))])),
              ])
              try await LanguageModelSession(model: model, transcript: history).respond(to: "Continue")
            } else {
              try await LanguageModelSession(model: model).respond { Attachment(PromptFile(file)) }
            }
            Issue.record("Expected unsupportedTranscriptContent for \(file.contentType)")
          } catch LanguageModelError.unsupportedTranscriptContent(let details) {
            #expect(details.unsupportedContent.count == 1)
          }
        }
      }
      for file in [text, pdf, word] {
        try await reject(file, support: .default)
        try await reject(file, support: .default, replay: true)
      }
      for data in [Data(), Data([0xFF]), Data([0x61, 0, 0x62])] {
        try await reject(.init(contentType: .plainText, content: data), support: declared)
      }
      try await reject(.init(contentType: .pdf, content: Data("not-a-pdf".utf8)), support: declared)
      try await reject(.init(contentType: docx, content: Data("Not a document".utf8)), support: declared)
      try await reject(.init(contentType: .zip, content: bytes), support: declared)
      #expect(transport.recordedRequests.isEmpty)
    }
  }
#endif
