import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing
import UniformTypeIdentifiers

@Suite("OpenRouter cross-model fallbacks, pre-flight validation, and configuration identity")
struct OpenRouterFallbackTests {
  @Test("Serializes models array (including >3 entries) alongside provider preferences on Chat and Responses")
  func modelsArraySerialization() async throws {
    let chatResponse = #"{"choices":[{"message":{"content":"Models chat"},"finish_reason":"stop"}]}"#
    let responsesSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_models","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Models responses"}]}],"usage":{"input_tokens":7,"output_tokens":3,"total_tokens":10}}}

      """
    let transport = StubHTTPTransport([
      .json(body: chatResponse),
      .stream(chunks: [Data(responsesSSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-models"),
      transport: transport,
    )
    let candidates = [
      " anthropic/claude-sonnet-4 ",
      "openai/gpt-5.2:nitro",
      "google/gemini-2.5-pro",
      "deepseek/deepseek-v3:exacto",
    ]
    let openRouter = OpenRouterOptions(
      provider: .init(sort: .by(.latency, partition: .none)),
      models: candidates,
    )

    let chatModel = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: endpoint,
      openRouter: openRouter,
    )
    let responsesModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: endpoint,
      openRouter: openRouter,
    )

    #expect(chatModel.openRouterOptions == openRouter)
    #expect(responsesModel.openRouterOptions == openRouter)

    let chatReply = try await LanguageModelSession(model: chatModel).respond(to: "Fallback test")
    #expect(chatReply.content == "Models chat")
    let responsesReply = try await LanguageModelSession(model: responsesModel).respond(to: "Fallback test")
    #expect(responsesReply.content == "Models responses")

    let expectedModels: TestJSON = .array([
      .string("anthropic/claude-sonnet-4"),
      .string("openai/gpt-5.2:nitro"),
      .string("google/gemini-2.5-pro"),
      .string("deepseek/deepseek-v3:exacto"),
    ])

    for index in [0, 1] {
      let body = try TestJSON.parse(try #require(transport.recordedRequests[index].body))
      #expect(body["model"] == .string("anthropic/claude-sonnet-4"))
      #expect(body["models"] == expectedModels)
      #expect(body["fallbacks"] == nil)
      #expect(body["provider"]?["sort"]?["by"] == .string("latency"))
      #expect(body["provider"]?["sort"]?["partition"] == .string("none"))
    }
  }

  @Test("Serializes fallbacks onto OpenRouter's models failover array up to the 3-entry ceiling on Chat and Responses")
  func fallbacksListSerialization() async throws {
    #expect(OpenRouterOptions.maxFallbacksCount == 3)

    let chatResponse = #"{"choices":[{"message":{"content":"Fallbacks chat"},"finish_reason":"stop"}]}"#
    let responsesSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_fb","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Fallbacks responses"}]}],"usage":{"input_tokens":7,"output_tokens":3,"total_tokens":10}}}

      """
    let transport = StubHTTPTransport([
      .json(body: chatResponse),
      .stream(chunks: [Data(responsesSSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-fb"),
      transport: transport,
    )
    let openRouter = OpenRouterOptions(
      fallbacks: [
        " openai/gpt-5.2 ",
        "google/gemini-2.5-pro",
        "deepseek/deepseek-v3",
      ]
    )

    let chatModel = OpenAIChatCompletionsModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: endpoint,
      openRouter: openRouter,
    )
    let responsesModel = OpenAIResponsesModel.openRouter(
      id: "anthropic/claude-sonnet-4",
      endpoint: endpoint,
      openRouter: openRouter,
    )

    let chatReply = try await LanguageModelSession(model: chatModel).respond(to: "Fallback list")
    #expect(chatReply.content == "Fallbacks chat")
    let responsesReply = try await LanguageModelSession(model: responsesModel).respond(to: "Fallback list")
    #expect(responsesReply.content == "Fallbacks responses")

    let expectedFailover: TestJSON = .array([
      .string("openai/gpt-5.2"),
      .string("google/gemini-2.5-pro"),
      .string("deepseek/deepseek-v3"),
    ])
    for index in [0, 1] {
      let body = try TestJSON.parse(try #require(transport.recordedRequests[index].body))
      #expect(body["model"] == .string("anthropic/claude-sonnet-4"))
      #expect(body["models"] == expectedFailover)
      #expect(body["fallbacks"] == nil)
    }
  }

  @Test("Pre-flight validation rejects mutually exclusive, empty, blank, and >3 fallback setups before auth or HTTP")
  func preFlightFallbackValidationBeforeAuthAndHTTP() async throws {
    let authCalls = Mutex<Int>(0)
    let transport = StubHTTPTransport([])
    let endpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey {
        authCalls.withLock { $0 += 1 }
        return "sk-should-not-run"
      },
      transport: transport,
    )

    let invalidConfigs: [(id: String, options: OpenRouterOptions)] = [
      (
        "anthropic/claude-sonnet-4",
        .init(models: ["openai/gpt-5.2"], fallbacks: ["google/gemini-2.5-pro"]),
      ),
      (
        "anthropic/claude-sonnet-4",
        .init(models: [], fallbacks: ["google/gemini-2.5-pro"]),
      ),
      (
        "anthropic/claude-sonnet-4",
        .init(models: []),
      ),
      (
        "anthropic/claude-sonnet-4",
        .init(models: ["openai/gpt-5.2", "   "]),
      ),
      (
        "anthropic/claude-sonnet-4",
        .init(models: [""]),
      ),
      (
        "anthropic/claude-sonnet-4",
        .init(fallbacks: []),
      ),
      (
        "anthropic/claude-sonnet-4",
        .init(fallbacks: ["openai/gpt-5.2", "\t\n"]),
      ),
      (
        "anthropic/claude-sonnet-4",
        .init(fallbacks: ["m1", "m2", "m3", "m4"]),
      ),
      (
        OpenRouterModelID.applying(.nitro, to: "   "),
        .default,
      ),
    ]

    for (modelID, options) in invalidConfigs {
      let chatModel = OpenAIChatCompletionsModel.openRouter(
        id: modelID,
        endpoint: endpoint,
        openRouter: options,
      )
      #expect {
        _ = try OpenAIChatCompletionsModel.Executor(configuration: chatModel.executorConfiguration)
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }
      await #expect {
        _ = try await LanguageModelSession(model: chatModel).respond(to: "Should fail locally")
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }

      let responsesModel = OpenAIResponsesModel.openRouter(
        id: modelID,
        endpoint: endpoint,
        openRouter: options,
      )
      #expect {
        _ = try OpenAIResponsesModel.Executor(configuration: responsesModel.executorConfiguration)
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }
      await #expect {
        _ = try await LanguageModelSession(model: responsesModel).respond(to: "Should fail locally")
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }
    }

    #expect(authCalls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test(
    "Pre-serialization injection preserves inline PDF and WAV audio attachments alongside OpenRouter routing fields")
  func preSerializationInjectionWithDocumentAndAudioAttachments() async throws {
    #if canImport(FoundationModels, _version: 2.1.14)
      guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        return
      }
      let pdfData = Data("%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n".utf8)
      let wavData = Data("RIFF\u{24}\u{00}\u{00}\u{00}WAVEfmt ".utf8)

      let chatResponse = #"{"choices":[{"message":{"content":"Read attachments"},"finish_reason":"stop"}]}"#
      let responsesSSE = """
        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_pdf","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Read attachments responses"}]}],"usage":{"input_tokens":30,"output_tokens":4,"total_tokens":34}}}

        """
      let transport = StubHTTPTransport([
        .json(body: chatResponse),
        .stream(chunks: [Data(responsesSSE.utf8)]),
      ])
      let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-pdf"), transport: transport)
      let routing = OpenRouterOptions(
        provider: .init(requireParameters: true, zdr: true),
        models: ["anthropic/claude-sonnet-4", "openai/gpt-5.2"],
      )

      var chatSupport = ModelSupport.openAIChatCompletions
      chatSupport.fileInputs = [.document(.pdf), .audio(.wav)]
      let chatModel = OpenAIChatCompletionsModel.openRouter(
        id: "anthropic/claude-sonnet-4",
        endpoint: endpoint,
        support: chatSupport,
        openRouter: routing,
      )
      let chatReply = try await LanguageModelSession(model: chatModel).respond(
        to: Prompt {
          "Summarize"
          Attachment(data: pdfData, contentType: .pdf)
          Attachment(data: wavData, contentType: .wav)
        }
      )
      #expect(chatReply.content == "Read attachments")

      var responsesSupport = ModelSupport.openAIResponses
      responsesSupport.fileInputs = [.document(.pdf), .audio(.wav)]
      let responsesModel = OpenAIResponsesModel.openRouter(
        id: "anthropic/claude-sonnet-4",
        endpoint: endpoint,
        support: responsesSupport,
        openRouter: routing,
      )
      let responsesReply = try await LanguageModelSession(model: responsesModel).respond(
        to: Prompt {
          "Summarize"
          Attachment(data: pdfData, contentType: .pdf)
          Attachment(data: wavData, contentType: .wav)
        }
      )
      #expect(responsesReply.content == "Read attachments responses")

      let expectedPDFBase64 = pdfData.base64EncodedString()
      let expectedWAVBase64 = wavData.base64EncodedString()
      let chatBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
      #expect(chatBody["provider"]?["require_parameters"] == .bool(true))
      #expect(chatBody["models"] == .array([.string("anthropic/claude-sonnet-4"), .string("openai/gpt-5.2")]))
      let chatParts = try #require(chatBody["messages"]?[0]?["content"]?.arrayValue)
      let chatFileData = try #require(
        chatParts.first(where: { $0["type"] == .string("file") })?["file"]?["file_data"]?.stringValue
      )
      #expect(chatFileData.contains(expectedPDFBase64))
      let chatAudioData = try #require(
        chatParts.first(where: { $0["type"] == .string("input_audio") })?["input_audio"]?["data"]?.stringValue
      )
      #expect(chatAudioData == expectedWAVBase64)

      let responsesBody = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
      #expect(responsesBody["provider"]?["zdr"] == .bool(true))
      #expect(responsesBody["models"] == .array([.string("anthropic/claude-sonnet-4"), .string("openai/gpt-5.2")]))
      let responsesParts = try #require(responsesBody["input"]?[0]?["content"]?.arrayValue)
      let responsesFileData = try #require(
        responsesParts.first(where: { $0["type"] == .string("input_file") })?["file_data"]?.stringValue
      )
      #expect(responsesFileData.contains(expectedPDFBase64))
      let responsesAudioURL = try #require(
        responsesParts.first(where: { $0["type"] == .string("input_audio") })?["audio_url"]?.stringValue
      )
      #expect(responsesAudioURL.contains(expectedWAVBase64))
    #endif
  }

  @Test("Executor.Configuration distinguishes every OpenRouter provider and fallback option on Chat and Responses")
  func exhaustiveExecutorConfigurationIdentity() {
    let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-id"))

    let variants: [OpenRouterOptions] = [
      .default,
      .init(provider: .init(order: ["anthropic"])),
      .init(provider: .init(allowFallbacks: false)),
      .init(provider: .init(requireParameters: true)),
      .init(provider: .init(dataCollection: .deny)),
      .init(provider: .init(zdr: true)),
      .init(provider: .init(enforceDistillableText: true)),
      .init(provider: .init(only: ["openai"])),
      .init(provider: .init(ignore: ["deepinfra"])),
      .init(provider: .init(quantizations: [.fp8])),
      .init(provider: .init(sort: .price)),
      .init(provider: .init(sort: .by(.price))),
      .init(provider: .init(sort: .by(.price, partition: .none))),
      .init(provider: .init(sort: .partition(.none))),
      .init(provider: .init(preferredMinThroughput: .scalar(50))),
      .init(provider: .init(preferredMinThroughput: .percentiles(p50: 50))),
      .init(provider: .init(preferredMaxLatency: .scalar(1.0))),
      .init(provider: .init(preferredMaxLatency: .percentiles(p90: 1.0))),
      .init(provider: .init(maxPrice: .init(prompt: 1.0))),
      .init(models: ["openai/gpt-5.2"]),
      .init(fallbacks: ["openai/gpt-5.2"]),
      .init(reasoningReplay: .disabled),
      .init(reasoningReplay: .replay(scope: .currentTurn)),
      .init(reasoningReplay: .replay(scope: .allTurns)),
    ]

    let chatConfigs =
      [
        OpenAIChatCompletionsModel(id: "m", endpoint: endpoint).executorConfiguration,
        OpenAIChatCompletionsModel.compatible(id: "m", endpoint: endpoint).executorConfiguration,
      ]
      + variants.map {
        OpenAIChatCompletionsModel.openRouter(id: "m", endpoint: endpoint, openRouter: $0).executorConfiguration
      }
    #expect(Set(chatConfigs).count == variants.count + 2)

    let responsesConfigs =
      [
        OpenAIResponsesModel(id: "m", endpoint: endpoint).executorConfiguration,
        OpenAIResponsesModel.compatible(id: "m", endpoint: endpoint).executorConfiguration,
      ]
      + variants.map {
        OpenAIResponsesModel.openRouter(id: "m", endpoint: endpoint, openRouter: $0).executorConfiguration
      }
    #expect(Set(responsesConfigs).count == variants.count + 2)
  }
}
