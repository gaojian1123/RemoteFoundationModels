import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Testing

@Suite("Gemini Interactions configuration")
struct GeminiInteractionsConfigurationTests {
  @Test(
    "Discovery and inference use the same explicit version and opaque prefix",
    arguments: [GeminiAPIVersion.v1, .v1beta], ["/", "//"],
  )
  func sharedVersion(_ version: GeminiAPIVersion, trailing: String) async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"models":[{"name":"models/selected"}]}"#),
      try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let prefix = "https://proxy.example.com:8443/a%2Fb//c\(trailing)"
    let endpoint = try RemoteEndpoint.gemini(
      baseURL: #require(URL(string: "\(prefix)?tenant=A%2BB#fragment")), apiVersion: version,
      authentication: .apiKey("test"), transport: transport,
    )
    let models = try await endpoint.listModels()
    let model = endpoint.interactionsModel(id: try #require(models.first?.id))
    try await LanguageModelSession(model: model).respond(to: "Hi")

    let requests = transport.recordedRequests
    try #require(requests.count == 2)
    #expect(requests[0].url.absoluteString == "\(prefix)\(version.rawValue)/models?tenant=A%2BB&pageSize=1000")
    #expect(model.endpointURL.absoluteString == "\(prefix)\(version.rawValue)/interactions?tenant=A%2BB")
    #expect(requests[1].url == model.endpointURL)
    #expect(requests.allSatisfy { $0.headers["x-goog-api-key"] == "test" })
  }

  @Test("An existing version, operation or OpenAI suffix is part of the supplied Gemini prefix")
  func opaquePrefix() throws {
    for prefix in ["proxy/v1", "v1beta", "v1beta/interactions", "v1beta/openai", "models", "%76%31/%69nteractions"] {
      let base = "https://example.test/\(prefix)"
      let endpoint = try RemoteEndpoint.gemini(baseURL: #require(URL(string: base)), authentication: .none)
      let model = endpoint.interactionsModel(id: "model")
      #expect(model.endpointURL.absoluteString == "\(base)/v1beta/interactions")
    }
  }

  @Test("Invalid model IDs fail before any request", arguments: ["", "   \n\t  "])
  func blankModelID(_ id: String) async throws {
    let transport = StubHTTPTransport()
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: id)
    do {
      _ = try GeminiInteractionsModel.Executor(configuration: model.executorConfiguration)
      Issue.record("Expected invalidConfiguration for blank Gemini model ID")
    } catch RemoteModelError.invalidConfiguration {
      // expected
    }
    do {
      try await LanguageModelSession(model: model).respond(to: "Hi")
      Issue.record("Expected invalidConfiguration for blank Gemini model ID")
    } catch RemoteModelError.invalidConfiguration {
      // expected
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("A v1 endpoint rejects preview streaming even with a v1beta-looking proxy prefix")
  func previewOnStableEndpoint() throws {
    let transport = StubHTTPTransport()
    let endpoint = try RemoteEndpoint.gemini(
      baseURL: #require(URL(string: "https://proxy.example/v1beta")), apiVersion: .v1,
      authentication: .none, transport: transport,
    )
    let model = endpoint.interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(functionCallArguments: .streamingPreview) },
    )
    do {
      _ = try GeminiInteractionsModel.Executor(configuration: model.executorConfiguration)
      Issue.record("Expected preview configuration to be rejected at executor creation")
    } catch let error as RemoteModelError {
      guard case .invalidConfiguration(let message) = error else { throw error }
      #expect(message.contains("v1beta"))
      #expect(!error.isRetryable)
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Executor identity includes the version, model and options but not runtime access")
  func defaultsAndKeylessConfiguration() {
    var options = GeminiInteractionsModel.Options(maxContinuations: -3)
    #expect(options.maxContinuations == 0)
    options.maxContinuations = -7
    #expect(options.maxContinuations == 0)
    options.imageEncoding = .losslessPNG

    let endpoint = RemoteEndpoint.gemini(authentication: .apiKey("key-A"))
    let model = endpoint.interactionsModel(
      id: "sample",
      configure: { $0.options = options },
    )
    let differentAccess = RemoteEndpoint.gemini(
      apiVersion: .v1beta, authentication: .apiKey("key-B"), extraHeaders: ["X-Trace-ID": "sample"],
      transport: StubHTTPTransport(),
    ).interactionsModel(
      id: model.id,
      configure: {
        $0.options = options
        $0.tokenUsageObserver = { _ in }
      },
    )
    let stable = RemoteEndpoint.gemini(apiVersion: .v1, authentication: .none).interactionsModel(
      id: model.id,
      configure: { $0.options = options },
    )
    let other = endpoint.interactionsModel(id: "other", configure: { $0.options = options })
    let defaults = endpoint.interactionsModel(id: model.id)
    #expect(model.apiVersion == .v1beta)
    #expect(model.baseURL == endpoint.baseURL)
    #expect(model.endpointURL.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
    #expect(model.capabilities.contains(.vision))
    #expect(model.capabilities.contains(.guidedGeneration))
    #expect(model.capabilities.contains(.reasoning))
    #expect(model.capabilities.contains(.toolCalling))
    #expect(Set([model.executorConfiguration, differentAccess.executorConfiguration]).count == 1)
    #expect(model.executorConfiguration != stable.executorConfiguration)
    #expect(model.executorConfiguration != other.executorConfiguration)
    #expect(model.executorConfiguration != defaults.executorConfiguration)
  }
}
