import CoreGraphics
import Foundation
import FoundationModels
import Testing
// Verifies single-import public API ergonomics under Swift 6.2 MemberImportVisibility without `@testable`.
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
    let auth: RemoteAuthentication = .apiKey("sk-demo")
    let observer: OutboundRequestObserver = { snapshot in
      _ = snapshot.url
      _ = snapshot.method
      _ = snapshot.hasImageAttachments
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
      outboundRequestObserver: observer,
    )
    let models: [DiscoveredModel] = try await client.listModels(
      baseURL: try #require(URL(string: "https://api.example.com")),
      protocol: .openAICompatible,
      authentication: auth,
    )
    #expect(models.map(\.id) == ["consumer-model"])
  }

  @Test("README Quick Start model, authentication, attachment, and discovery signatures compile cleanly")
  func readmeQuickStartSignaturesCompile() throws {
    let apiKey = "sk-readme"
    let gemini = GeminiInteractionsModel(
      modelID: "gemini-2.5-flash",
      authentication: .apiKey(apiKey),
      options: GeminiInteractionsOptions(
        apiVersion: .v1beta,
        storagePolicy: .notStored,
        cacheControl: .providerDefault,
        thinkingSummaries: .auto,
        imageResolution: .high,
        maxContinuations: 4,
      ),
    )
    let chat = OpenAIChatCompletionsModel(
      baseURL: URL(string: "https://api.openai.com/v1")!,
      modelID: "gpt-4.1",
      authentication: .apiKey(apiKey),
    )
    let responses = OpenAIResponsesModel(
      baseURL: URL(string: "https://api.openai.com/v1")!,
      modelID: "gpt-5",
      authentication: .apiKey(apiKey),
    )

    #expect(gemini.endpointURL.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
    #expect(chat.endpointURL.absoluteString == "https://api.openai.com/v1/chat/completions")
    #expect(responses.endpointURL.absoluteString == "https://api.openai.com/v1/responses")

    let authVariants: [RemoteAuthentication] = [
      .apiKey("..."),
      .apiKeyProvider { apiKey },
      .header(name: "api-key") { apiKey },
      .headersProvider { ["X-Gateway-Token": apiKey] },
      .none,
    ]
    #expect(authVariants.count == 5)

    let geminiSession = LanguageModelSession(model: gemini, instructions: "Answer concisely.")
    let chatSession = LanguageModelSession(model: chat)
    let responsesSession = LanguageModelSession(model: responses)
    _ = (geminiSession, chatSession, responsesSession)

    // Compile-check README call patterns without performing network I/O.
    let _: @Sendable (CGImage) async throws -> Void = { cgImage in
      let _ = try await geminiSession.respond(
        to: Prompt("Explain structured concurrency in one paragraph."),
        contextOptions: ContextOptions(reasoningLevel: .moderate),
      )
      for try await snapshot in chatSession.streamResponse(to: Prompt("Write a haiku about Swift.")) {
        _ = snapshot.content
      }
      let _ = try await responsesSession.respond(to: Prompt("Summarize the latest meeting notes."))
      let prompt = Prompt {
        "Extract line items from this receipt."
        Attachment(cgImage).label("Receipt photo")
      }
      let _ = try await chatSession.respond(to: prompt)
      let client = ModelDiscoveryClient()
      _ = try await client.listModels(
        baseURL: GeminiInteractionsModel.defaultBaseURL,
        protocol: .geminiNative(apiVersion: "v1beta"),
        authentication: .apiKey(apiKey),
      )
      _ = try await client.listModels(
        baseURL: URL(string: "https://api.openai.com")!,
        protocol: .openAICompatible,
        authentication: .apiKey(apiKey),
      )
    }
  }
}
