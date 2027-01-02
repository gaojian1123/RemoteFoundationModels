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

  @Test("A v1 endpoint rejects argument streaming even with a v1beta-looking proxy prefix")
  func streamingOnStableEndpoint() throws {
    let transport = StubHTTPTransport()
    let endpoint = try RemoteEndpoint.gemini(
      baseURL: #require(URL(string: "https://proxy.example/v1beta")), apiVersion: .v1,
      authentication: .none, transport: transport,
    )
    let model = endpoint.interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(functionCallArguments: .streaming) },
    )
    do {
      _ = try GeminiInteractionsModel.Executor(configuration: model.executorConfiguration)
      Issue.record("Expected streaming configuration on v1 to be rejected at executor creation")
    } catch let error as RemoteModelError {
      guard case .invalidConfiguration(let message) = error else { throw error }
      #expect(message.contains("v1beta"))
      #expect(!error.isRetryable)
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Maps and speech reject invalid static values without restricting voice names")
  func mediaAndMapsConfiguration() throws {
    let endpoint = RemoteEndpoint.gemini(authentication: .none)
    let invalid: [GeminiInteractionsModel] = [
      endpoint.interactionsModel(id: "m", hostedTools: [.googleMaps(.init(latitude: .nan))]),
      endpoint.interactionsModel(id: "m", hostedTools: [.googleMaps(.init(longitude: .infinity))]),
      endpoint.interactionsModel(id: "m", hostedTools: [.googleMaps(.init(latitude: -90.1))]),
      endpoint.interactionsModel(id: "m", hostedTools: [.googleMaps(.init(longitude: 180.1))]),
      endpoint.interactionsModel(id: "m") { $0.speechConfig = .voices([.init(voice: "Kore"), .init(voice: "\n")]) },
      endpoint.interactionsModel(id: "m") { $0.speechConfig = .speakers([.init(speaker: "", voice: "Kore")]) },
      endpoint.interactionsModel(id: "m") { $0.speechConfig = .speakers([.init(speaker: "Joe", voice: " ")]) },
    ]
    for model in invalid {
      #expect {
        _ = try GeminiInteractionsModel.Executor(configuration: model.executorConfiguration)
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }
    }
    for location in [
      GeminiInteractionsModel.HostedTool.GoogleMaps(latitude: -90, longitude: 180),
      .init(latitude: 90, longitude: -180), .init(latitude: 0), .init(longitude: 0),
    ] {
      let model = endpoint.interactionsModel(id: "m", hostedTools: [.googleMaps(location)]) {
        $0.speechConfig = .speakers([.init(speaker: "Joe", voice: "custom-voice")])
      }
      _ = try GeminiInteractionsModel.Executor(configuration: model.executorConfiguration)
    }
  }

  @Test("Gemini rejects unknown versions and unsupported image settings when decoding")
  func unknownWireValues() throws {
    let decoder = JSONDecoder()
    for version in ["v1alpha", " v1beta ", "../v1", "v1beta/models"] {
      #expect(GeminiAPIVersion(rawValue: version) == nil)
    }
    #expect(GeminiInteractionsModel.ImageResolution(rawValue: "super_high") == nil)
    for json in [#"{"mimeType":"image/custom"}"#, #"{"aspectRatio":"16x9"}"#, #"{"imageSize":"16K"}"#] {
      #expect(throws: DecodingError.self) {
        try decoder.decode(GeminiInteractionsModel.ResponseFormat.ImageConfig.self, from: Data(json.utf8))
      }
    }
  }

  @Test("File search and duplicate hosted tools fail at executor creation")
  func eagerHostedToolValidation() throws {
    let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: StubHTTPTransport())
    let invalidModels: [GeminiInteractionsModel] = [
      endpoint.interactionsModel(id: "m", hostedTools: [.googleSearch(), .googleSearch()]),
      endpoint.interactionsModel(id: "m", hostedTools: [.fileSearch(.init(fileSearchStoreNames: []))]),
      endpoint.interactionsModel(
        id: "m", hostedTools: [.fileSearch(.init(fileSearchStoreNames: ["fileSearchStores/a", "  "]))],
      ),
      endpoint.interactionsModel(
        id: "m", hostedTools: [.fileSearch(.init(fileSearchStoreNames: ["fileSearchStores/a"], topK: 0))],
      ),
      endpoint.interactionsModel(
        id: "m", hostedTools: [.fileSearch(.init(fileSearchStoreNames: ["fileSearchStores/a"], topK: -2))],
      ),
    ]
    for model in invalidModels {
      do {
        _ = try GeminiInteractionsModel.Executor(configuration: model.executorConfiguration)
        Issue.record("Expected invalidConfiguration at Gemini Executor.init(configuration:)")
      } catch RemoteModelError.invalidConfiguration {
        // expected
      }
    }
  }

  @Test("Gemini v1 rejects beta-only image options for both defaults and turn overrides before authentication")
  func betaOnlyImageFormats() async throws {
    let failAuth = RemoteAuthentication.apiKey {
      Issue.record("Invalid image format must fail before auth")
      throw CancellationError()
    }
    let endpoint = RemoteEndpoint.gemini(apiVersion: .v1, authentication: failAuth, transport: StubHTTPTransport())
    for config in [GeminiInteractionsModel.ResponseFormat.ImageConfig(imageSize: .size8K), .init(mimeType: .png)] {
      let formats: [GeminiInteractionsModel.ResponseFormat] = [.text, .image(config)]
      let model = endpoint.interactionsModel(id: "m") { $0.responseFormats = formats }
      #expect {
        _ = try GeminiInteractionsModel.Executor(configuration: model.executorConfiguration)
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }
      let controls = GeminiInteractionsModel.TurnControls(responseFormats: .set(formats))
      await #expect {
        _ = try await LanguageModelSession(model: endpoint.interactionsModel(id: "m")).respond(
          to: "Draw", metadata: controls.requestMetadata,
        )
      } throws: { error in
        guard case RemoteModelError.invalidRequest = error else { return false }
        return true
      }
    }
  }

  @Test("Gemini preserves typed output image settings on v1 and v1beta")
  func typedImageFormats() async throws {
    let response = try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse")
    let transport = StubHTTPTransport([response, response])
    let stable = RemoteEndpoint.gemini(apiVersion: .v1, authentication: .none, transport: transport)
      .interactionsModel(id: "m") {
        $0.responseFormats = [.image(.init(aspectRatio: .ratio16x9, imageSize: .size4K, mimeType: .jpeg))]
      }
    try await LanguageModelSession(model: stable).respond(to: "Draw")
    let beta = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "m")
    let controls = GeminiInteractionsModel.TurnControls(
      responseFormats: .set([.image(.init(aspectRatio: .ratio1x8, imageSize: .size8K, mimeType: .png))])
    )
    try await LanguageModelSession(model: beta).respond(to: "Draw", metadata: controls.requestMetadata)
    let formats = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body))["response_format"] }
    #expect(
      formats == [
        .object([
          "type": .string("image"), "aspect_ratio": .string("16:9"), "image_size": .string("4K"),
          "mime_type": .string("image/jpeg"),
        ]),
        .object([
          "type": .string("image"), "aspect_ratio": .string("1:8"), "image_size": .string("8K"),
          "mime_type": .string("image/png"),
        ]),
      ])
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
