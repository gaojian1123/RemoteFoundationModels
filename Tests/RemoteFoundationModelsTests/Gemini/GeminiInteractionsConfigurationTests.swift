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

  @Test("Maps, speech and image options reject invalid static values without restricting valid custom values")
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
      endpoint.interactionsModel(id: "m") { $0.responseFormats = [.image(.init(mimeType: " \t"))] },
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
        $0.responseFormats = [.image(.init(mimeType: "image/custom"))]
      }
      _ = try GeminiInteractionsModel.Executor(configuration: model.executorConfiguration)
    }
  }

  @Test("Open Gemini wire structs, FileSearch, and duplicate hosted tools validate eagerly in endpoint/Executor.init")
  func openWireStructsAndEagerExecutorValidation() async throws {
    // 1. Custom GeminiAPIVersion string literal works, whitespace normalizes consistently, and invalid segments are rejected.
    let customProxy = try #require(URL(string: "https://proxy.example.test"))
    let customVersionEndpoint: RemoteEndpoint<GeminiAPI> = try RemoteEndpoint.gemini(
      baseURL: customProxy,
      apiVersion: "v1alpha",
      authentication: .none,
    )
    #expect(customVersionEndpoint.apiVersion == "v1alpha")
    #expect(
      customVersionEndpoint.interactionsModel(id: "m").endpointURL.absoluteString
        == "https://proxy.example.test/v1alpha/interactions")

    let paddedEndpoint = RemoteEndpoint.gemini(apiVersion: " v1beta ", authentication: .none)
    let canonicalEndpoint = RemoteEndpoint.gemini(apiVersion: .v1beta, authentication: .none)
    #expect(paddedEndpoint.apiVersion == .v1beta)
    #expect(paddedEndpoint.interactionsModel(id: "m").apiVersion == .v1beta)
    #expect(
      paddedEndpoint.interactionsModel(id: "m").executorConfiguration
        == canonicalEndpoint.interactionsModel(id: "m").executorConfiguration)

    let invalidVersions = [
      "", "   \n", ".", "..", "../../tenant-b/v1", "../\u{0301}tenant-b",
      "v1beta/models", "v1/\u{0301}models", "v1\\evil", "v1?a=1", "v1#frag", "v1 beta", "v1\u{0000}a",
    ]
    for badVersion in invalidVersions {
      do {
        _ = try RemoteEndpoint.gemini(
          baseURL: customProxy,
          apiVersion: GeminiAPIVersion(rawValue: badVersion),
          authentication: .none,
        )
        Issue.record("Expected invalidConfiguration for GeminiAPIVersion '\(badVersion)' with baseURL")
      } catch RemoteModelError.invalidConfiguration {
        // expected
      }

      // Non-throwing built-in overload never crashes and fails cleanly on listModels and Executor.init.
      let transport = StubHTTPTransport()
      let builtInInvalid = RemoteEndpoint.gemini(
        apiVersion: GeminiAPIVersion(rawValue: badVersion),
        authentication: .none,
        transport: transport,
      )
      do {
        _ = try await builtInInvalid.listModels()
        Issue.record("Expected invalidConfiguration on listModels for GeminiAPIVersion '\(badVersion)'")
      } catch RemoteModelError.invalidConfiguration {
        // expected
      }
      do {
        _ = try GeminiInteractionsModel.Executor(
          configuration: builtInInvalid.interactionsModel(id: "m").executorConfiguration
        )
        Issue.record("Expected invalidConfiguration on Executor.init for GeminiAPIVersion '\(badVersion)'")
      } catch RemoteModelError.invalidConfiguration {
        // expected
      }
      #expect(transport.recordedRequests.isEmpty)
    }

    // 2. Open RawRepresentable wire structs round-trip single-string Codable and support custom literals.
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let customVer: GeminiAPIVersion = "v1alpha"
    let customRes: GeminiInteractionsModel.ImageResolution = "super_high"
    let customSize: GeminiInteractionsModel.ResponseFormat.ImageSize = "16K"
    #expect(try decoder.decode(GeminiAPIVersion.self, from: encoder.encode(customVer)) == customVer)
    #expect(
      try decoder.decode(GeminiInteractionsModel.ImageResolution.self, from: encoder.encode(customRes)) == customRes)
    #expect(
      try decoder.decode(GeminiInteractionsModel.ResponseFormat.ImageSize.self, from: encoder.encode(customSize))
        == customSize)
    #expect(GeminiInteractionsModel.Options.default.imageResolution == nil)

    // 3. Static validation in GeminiInteractionsModel.Executor.init rejects invalid options and hostedTools.
    let endpoint = RemoteEndpoint.gemini(authentication: .none, transport: StubHTTPTransport())
    let invalidModels: [GeminiInteractionsModel] = [
      endpoint.interactionsModel(id: "m") { $0.imageResolution = "  " },
      endpoint.interactionsModel(id: "m") {
        $0.responseFormats = [.image(.init(imageSize: " "))]
      },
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

    // Per-turn image configuration must fail before authentication.
    let failAuth = RemoteAuthentication.apiKey {
      Issue.record("Invalid per-turn image format must fail before auth")
      throw CancellationError()
    }
    let imageModel = RemoteEndpoint.gemini(authentication: failAuth, transport: StubHTTPTransport())
      .interactionsModel(id: "m") {
        $0.responseFormats = [.text, .image()]
      }
    for config in [GeminiInteractionsModel.ResponseFormat.ImageConfig(imageSize: "   "), .init(mimeType: "\n")] {
      await #expect {
        _ = try await LanguageModelSession(model: imageModel).respond(
          to: "Draw",
          metadata: GeminiInteractionsModel.TurnControls(responseFormats: .set([.image(config)])).requestMetadata,
        )
      } throws: { error in
        guard case RemoteModelError.invalidRequest = error else { return false }
        return true
      }
    }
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
