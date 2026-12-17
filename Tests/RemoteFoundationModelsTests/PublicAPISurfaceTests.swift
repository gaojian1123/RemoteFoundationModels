import CoreGraphics
import Foundation
import FoundationModels
import Testing
// Verifies single-import public API ergonomics under Swift 6 MemberImportVisibility without `@testable`.
import RemoteFoundationModels

private struct DummyConsumerTransport: HTTPTransport {
  func data(for request: HTTPRequest) async throws -> HTTPResponse {
    HTTPResponse(
      statusCode: 200,
      headers: HTTPHeaders(["Content-Type": "application/json"]),
      body: Data(#"{"data":[{"id":"consumer-model"}]}"#.utf8),
      finalURL: request.url,
    )
  }

  func stream(for request: HTTPRequest) async throws -> HTTPStreamResponse {
    HTTPStreamResponse(
      statusCode: 200,
      headers: HTTPHeaders(),
      finalURL: request.url,
      chunks: AsyncThrowingStream { $0.finish() },
    )
  }
}

@Generable
private struct ReadmeReceiptSummary {
  @Guide(description: "Merchant name")
  var merchant: String

  @Guide(description: "Confidence score from 1 to 10", .range(1...10))
  var confidence: Int
}

private struct ReadmeWeatherTool: Tool {
  let name = "get_weather"
  let description = "Return the current weather for a city."

  @Generable
  struct Arguments {
    @Guide(description: "City name")
    var city: String
  }

  func call(arguments: Arguments) async throws -> String {
    "Sunny, 22°C in \(arguments.city)"
  }
}

@Suite("Single-Import Public API Surface")
struct PublicAPISurfaceTests {
  @Test("Consumer importing only RemoteFoundationModels can access all public types and conform to HTTPTransport")
  func singleImportConsumerErgonomics() async throws {
    let storage: ServerStoragePolicy = .notStored
    let cacheControl: ImplicitCacheControl = .providerDefault
    let retry: RetryPolicy = .default
    let imageEncoding = ImageEncoding(
      format: .jpeg(quality: 0.78, backgroundColor: .white),
      maxLongEdge: 1536,
      metadataPolicy: .stripAll,
    )
    let pngEncoding: ImageEncoding = .losslessPNG
    let passthroughEncoding: ImageEncoding = .passthrough(
      allowedFormats: [.jpeg, .png],
      fallback: .init(
        format: .png(backgroundColor: .black),
        maxLongEdge: nil,
        metadataPolicy: .preserveExcludingLocation,
      ),
    )
    let pdfOptions = PDFAttachmentOptions.default
    #expect(pdfOptions.maxTotalBytes == 10 * 1024 * 1024)
    let auth: RemoteAuthentication = .apiKey("sk-demo")
    let observer: OutboundRequestObserver = { snapshot in
      _ = snapshot.url
      _ = snapshot.method
      _ = snapshot.hasImageAttachments
      _ = snapshot.hasPDFAttachments
      _ = snapshot.bodyData
    }
    let defaultTransport: any HTTPTransport = URLSessionHTTPTransport.shared
    let configuredTransport = URLSessionHTTPTransport(
      configuration: .init(
        maxErrorBodyBytes: 8192,
        redirectPolicy: .custom { context in
          context.isSameOrigin ? .follow(preservingCredentials: true) : .refuse
        },
        maxRedirects: 5,
        configureSession: { config in
          config.waitsForConnectivity = true
        },
        authenticationChallengeHandler: { _ in
          (.performDefaultHandling, nil)
        },
      )
    )
    defer { configuredTransport.invalidateAndCancel() }
    _ = (defaultTransport, pngEncoding, passthroughEncoding)
    let encodingError = ImageEncodingError.encodingFailed(mimeType: "image/png")
    #expect(encodingError.errorDescription?.contains("image/png") == true)

    let obj: JSONObject = ["key": .string("value")]
    let val: JSONValue = .object(obj)
    #expect(val["key"]?.stringValue == "value")
    #expect(storage == .notStored)
    #expect(cacheControl == .providerDefault)
    #expect(retry.maxRetries == 2)
    #expect(imageEncoding.mode == .normalize(.init(format: .jpeg(quality: 0.78), maxLongEdge: 1536)))
    #expect(configuredTransport.maxErrorBodyBytes == 8192)

    let error = RemoteModelError.quotaExceeded(statusCode: 402, providerCode: "resource_exhausted", message: "Billing")
    #expect(error.isQuotaExhausted == true)
    #expect(error.isRetryable == false)
    let challengeError = RemoteModelError.authenticationChallengeCancelled(
      authenticationMethod: NSURLAuthenticationMethodServerTrust,
      host: "api.example.com",
    )
    #expect(challengeError.isRetryable == false)

    let client = ModelDiscoveryClient(
      transport: DummyConsumerTransport(),
      retryPolicy: .disabled,
      requestTimeout: .seconds(15),
      outboundRequestObserver: observer,
    )
    let models: [DiscoveredModel] = try await client.listModels(
      baseURL: try #require(URL(string: "https://api.example.com")),
      protocol: .openAICompatible,
      authentication: auth,
    )
    #expect(models.map(\.id) == ["consumer-model"])

    // Newly Hashable public value types and .default enum properties.
    #expect(ImageEncoding.MetadataPolicy.default == .stripAll)
    #expect(ModelDiscoveryAuthStyle.default == .bearer)
    let sampleURL = try #require(URL(string: "https://api.example.com"))
    let _: Set<HTTPRequest> = [HTTPRequest(url: sampleURL)]
    let _: Set<HTTPResponse> = [HTTPResponse(statusCode: 200)]
    let _: Set<OutboundRequestSnapshot> = [OutboundRequestSnapshot(url: sampleURL, method: "GET")]
    let _: Set<EncodedImage> = [EncodedImage(data: Data(), mimeType: "image/png", pixelWidth: 1, pixelHeight: 1)]
    let _: Set<ImageEncodingError> = [encodingError]
    let _: Set<RemoteModelError> = [error, challengeError]
    let _: Set<JSONParsingError> = [JSONParsingError("bad")]
    let _: Set<URLSessionHTTPTransport.RedirectContext> = [
      .init(
        originalURL: sampleURL,
        currentURL: sampleURL,
        redirectedURL: sampleURL,
        statusCode: 302,
        isSameOrigin: true,
        isHTTPSDowngrade: false,
        redirectCount: 1,
      )
    ]
    let _: Set<URLSessionHTTPTransport.RedirectDecision> = [.follow(preservingCredentials: true), .refuse, .stop]
    let _: Set<ModelDiscoveryPage> = [ModelDiscoveryPage(models: models)]
  }

  @Test("README Quick Start, guides, authentication, observability, and discovery signatures compile cleanly")
  func readmeQuickStartSignaturesCompile() throws {
    let apiKey = "sk-readme"
    let responses = OpenAIResponsesModel(
      baseURL: OpenAIResponsesModel.defaultBaseURL,
      modelID: "gpt-5",
      authentication: .apiKey(apiKey),
      options: OpenAIResponsesOptions(pdfAttachments: .default),
      outboundRequestObserver: { snapshot in
        _ = (snapshot.method, snapshot.url, snapshot.hasImageAttachments, snapshot.hasPDFAttachments)
      },
      tokenUsageObserver: { usage in
        _ = (usage.inputTokens, usage.outputTokens, usage.cachedInputTokens, usage.reasoningTokens)
      },
    )
    let openRouterResponses = OpenAIResponsesModel(
      baseURL: URL(string: "https://openrouter.ai/api/v1")!,
      modelID: "openai/gpt-5-mini",
      authentication: .apiKey(apiKey),
      options: OpenAIResponsesOptions(
        includesEncryptedReasoning: false,
        replaysItemIDs: false,
      ),
    )
    let ollamaResponses = OpenAIResponsesModel(
      baseURL: URL(string: "http://localhost:11434/v1")!,
      modelID: "qwen3:8b",
      authentication: .none,
      options: OpenAIResponsesOptions(
        includesEncryptedReasoning: false,
        replaysItemIDs: false,
        usesStrictToolSchemas: false,
      ),
    )
    let vllmResponses = OpenAIResponsesModel(
      baseURL: URL(string: "http://localhost:8000/v1")!,
      modelID: "Qwen/Qwen3-8B",
      authentication: .none,
      options: OpenAIResponsesOptions(
        includesEncryptedReasoning: false,
        replaysItemIDs: false,
      ),
    )
    let chat = OpenAIChatCompletionsModel(
      baseURL: OpenAIChatCompletionsModel.defaultBaseURL,
      modelID: "gpt-4.1",
      authentication: .apiKey(apiKey),
      options: OpenAIChatCompletionsOptions(pdfAttachments: .default),
    )
    let gemini = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-2.5-flash",
      authentication: .apiKey(apiKey),
      options: GeminiInteractionsOptions(
        schemaEncoding: .portable,
        pdfAttachments: .default,
      ),
    )
    let localModel = OpenAIChatCompletionsModel(
      baseURL: URL(string: "http://localhost:11434/v1")!,
      modelID: "qwen3:8b",
      authentication: .none,
      options: OpenAIChatCompletionsOptions(
        schemaEncoding: .portable,
        usesStrictToolSchemas: false,
        usesLegacyMaxTokens: true,
        includesStreamUsage: false,
      ),
    )
    let openAISchemaModes: [OpenAISchemaEncoding] = [.strict, .portable, .jsonObject]
    let geminiSchemaModes: [GeminiSchemaEncoding] = [.strict, .portable]
    #expect(openAISchemaModes.count == 3)
    #expect(geminiSchemaModes.count == 2)

    // Symmetric public API surface across all three adapters.
    #expect(responses.baseURL == OpenAIResponsesModel.defaultBaseURL)
    #expect(responses.modelID == "gpt-5")
    #expect(responses.options.pdfAttachments == .default)
    #expect(OpenAIResponsesModel.defaultCapabilities.contains(.vision))
    #expect(responses.capabilities.contains(.toolCalling))
    #expect(chat.baseURL == OpenAIChatCompletionsModel.defaultBaseURL)
    #expect(chat.modelID == "gpt-4.1")
    #expect(chat.options.pdfAttachments == .default)
    #expect(OpenAIChatCompletionsModel.defaultCapabilities.contains(.vision))
    #expect(chat.capabilities.contains(.toolCalling))
    #expect(gemini.baseURL == GeminiInteractionsModel.defaultBaseURL)
    #expect(gemini.modelID == "gemini-2.5-flash")
    #expect(gemini.options.pdfAttachments == .default)
    #expect(GeminiInteractionsModel.defaultCapabilities.contains(.vision))
    #expect(gemini.capabilities.contains(.toolCalling))
    #expect(OpenAIResponsesOptions.default == OpenAIResponsesOptions())
    #expect(OpenAIChatCompletionsOptions.default == OpenAIChatCompletionsOptions())
    #expect(GeminiInteractionsOptions.default == GeminiInteractionsOptions())

    let _: Set<OpenAIResponsesModel.Executor.Configuration> = [responses.executorConfiguration]
    let _: Set<OpenAIChatCompletionsModel.Executor.Configuration> = [chat.executorConfiguration]
    let _: Set<GeminiInteractionsModel.Executor.Configuration> = [gemini.executorConfiguration]
    _ = try JSONEncoder().encode(responses.options)
    _ = try JSONEncoder().encode(chat.options)
    _ = try JSONEncoder().encode(gemini.options)

    #expect(responses.endpointURL.absoluteString == "https://api.openai.com/v1/responses")
    #expect(openRouterResponses.endpointURL.absoluteString == "https://openrouter.ai/api/v1/responses")
    #expect(ollamaResponses.endpointURL.absoluteString == "http://localhost:11434/v1/responses")
    #expect(vllmResponses.endpointURL.absoluteString == "http://localhost:8000/v1/responses")
    #expect(chat.endpointURL.absoluteString == "https://api.openai.com/v1/chat/completions")
    #expect(gemini.endpointURL.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
    #expect(localModel.endpointURL.absoluteString == "http://localhost:11434/v1/chat/completions")

    let authVariants: [RemoteAuthentication] = [
      .apiKey("..."),
      .apiKey { apiKey },
      .header(name: "api-key", value: apiKey),
      .header(name: "api-key") { apiKey },
      .headers(["X-Gateway-Token": apiKey]),
      .headers { ["X-Gateway-Token": apiKey] },
      .none,
    ]
    #expect(authVariants.count == 7)

    let responsesSession = LanguageModelSession(model: responses, instructions: "Answer concisely.")
    let chatSession = LanguageModelSession(model: chat)
    let geminiSession = LanguageModelSession(model: gemini, instructions: "Answer concisely.")
    let toolSession = LanguageModelSession(model: responses, tools: [ReadmeWeatherTool()])
    _ = (responsesSession, chatSession, geminiSession, toolSession)

    // Compile-check README call patterns without performing network I/O.
    let _: @Sendable (CGImage) async throws -> Void = { cgImage in
      let _ = try await responsesSession.respond(to: Prompt("Summarize the latest meeting notes."))
      for try await snapshot in chatSession.streamResponse(to: Prompt("Write a haiku about Swift.")) {
        _ = snapshot.content
      }
      let _ = try await geminiSession.respond(
        to: Prompt("Explain structured concurrency in one paragraph."),
        contextOptions: ContextOptions(reasoningLevel: .moderate),
      )
      let structured = try await responsesSession.respond(
        to: Prompt("Extract the merchant from: Blue Bottle Coffee, $6.50."),
        generating: ReadmeReceiptSummary.self,
      )
      _ = (structured.content.merchant, structured.content.confidence)
      let structuredStream = responsesSession.streamResponse(
        to: Prompt("Extract the merchant from: Blue Bottle Coffee, $6.50."),
        generating: ReadmeReceiptSummary.self,
      )
      for try await partial in structuredStream {
        _ = partial.content.merchant
      }
      let _ = try await toolSession.respond(to: "What's the weather in Tokyo?")
      let prompt = Prompt {
        "Extract line items from this receipt."
        Attachment(cgImage).label("Receipt photo")
      }
      let _ = try await chatSession.respond(to: prompt)
      let client = ModelDiscoveryClient()
      _ = try await client.listModels(
        baseURL: OpenAIResponsesModel.defaultBaseURL,
        protocol: .openAICompatible,
        authentication: .apiKey(apiKey),
      )
      _ = try await client.listModels(
        baseURL: GeminiInteractionsModel.defaultBaseURL,
        protocol: .geminiNative(apiVersion: .v1beta),
        authentication: .apiKey(apiKey),
      )
    }
  }
}
