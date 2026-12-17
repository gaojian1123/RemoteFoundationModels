import Foundation
import FoundationModels
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("GeminiInteractions Configuration & URL Normalization")
struct GeminiInteractionsConfigurationTests {
  @Test("Resolves interactions endpoint URLs without duplicating version segments or /interactions")
  func resolvesInteractionsURLs() throws {
    let cases: [(base: String, version: GeminiAPIVersion, expected: String)] = [
      (
        "https://generativelanguage.googleapis.com",
        .v1beta,
        "https://generativelanguage.googleapis.com/v1beta/interactions",
      ),
      (
        "https://generativelanguage.googleapis.com/",
        .v1beta,
        "https://generativelanguage.googleapis.com/v1beta/interactions",
      ),
      (
        "https://generativelanguage.googleapis.com/v1beta",
        .v1beta,
        "https://generativelanguage.googleapis.com/v1beta/interactions",
      ),
      (
        "https://generativelanguage.googleapis.com/v1beta/",
        .v1beta,
        "https://generativelanguage.googleapis.com/v1beta/interactions",
      ),
      (
        "https://generativelanguage.googleapis.com/v1",
        .v1beta,
        "https://generativelanguage.googleapis.com/v1/interactions",
      ),
      (
        "https://generativelanguage.googleapis.com",
        .v1,
        "https://generativelanguage.googleapis.com/v1/interactions",
      ),
      (
        "https://generativelanguage.googleapis.com/v1alpha/interactions/",
        .v1beta,
        "https://generativelanguage.googleapis.com/v1alpha/interactions",
      ),
      (
        "https://generativelanguage.googleapis.com/v1beta/interactions",
        .v1beta,
        "https://generativelanguage.googleapis.com/v1beta/interactions",
      ),
      (
        "https://generativelanguage.googleapis.com/v1beta/openai/",
        .v1beta,
        "https://generativelanguage.googleapis.com/v1beta/interactions",
      ),
      (
        "https://proxy.example.com:8443/gemini?foo=bar#frag",
        .custom("v2beta"),
        "https://proxy.example.com:8443/gemini/v2beta/interactions",
      ),
      (
        "https://proxy.example.com/custom-stage",
        .custom("custom-stage"),
        "https://proxy.example.com/custom-stage/interactions",
      ),
    ]

    for testCase in cases {
      let baseURL = try #require(URL(string: testCase.base))
      let model = GeminiInteractionsModel(
        baseURL: baseURL,
        modelID: "gemini-3-flash",
        authentication: .apiKey("gm-key"),
        options: GeminiInteractionsOptions(apiVersion: testCase.version),
      )
      #expect(model.endpointURL.absoluteString == testCase.expected)
    }
  }

  @Test("Executor init fails fast on invalid baseURL schemes, missing hosts, or blank modelID")
  func executorInitValidatesBaseURLAndModelID() throws {
    let invalidURLs = [
      "ftp://generativelanguage.googleapis.com",
      "https:///v1beta",
      "v1beta/interactions",
    ]

    for raw in invalidURLs {
      let url = try #require(URL(string: raw))
      let invalidModel = GeminiInteractionsModel(
        baseURL: url,
        modelID: "gemini-3-flash",
        authentication: .none,
      )
      do {
        _ = try GeminiInteractionsModel.Executor(configuration: invalidModel.executorConfiguration)
        Issue.record("Expected RemoteModelError.incompatibleEndpoint for '\(raw)'")
      } catch let error as RemoteModelError {
        if case .incompatibleEndpoint(let statusCode, _, _) = error {
          #expect(statusCode == nil)
        } else {
          Issue.record("Expected incompatibleEndpoint for '\(raw)', got \(error)")
        }
      } catch {
        Issue.record("Expected RemoteModelError for '\(raw)', got \(error)")
      }
    }

    for blankModelID in ["", "   \n\t  "] {
      let blankModel = GeminiInteractionsModel(
        baseURL: GeminiInteractionsModel.defaultBaseURL,
        modelID: blankModelID,
        authentication: .none,
      )
      do {
        _ = try GeminiInteractionsModel.Executor(configuration: blankModel.executorConfiguration)
        Issue.record("Expected RemoteModelError.incompatibleEndpoint for blank modelID")
      } catch let error as RemoteModelError {
        if case .incompatibleEndpoint(let statusCode, _, _) = error {
          #expect(statusCode == nil)
        } else {
          Issue.record("Expected incompatibleEndpoint for blank modelID, got \(error)")
        }
      } catch {
        Issue.record("Expected RemoteModelError for blank modelID, got \(error)")
      }
    }
  }

  @Test("Respond rejects invalid baseURL and blank modelID before issuing any network request")
  func respondValidatesBaseURLAndModelID() async throws {
    let invalidURL = try #require(URL(string: "ftp://generativelanguage.googleapis.com"))
    let invalidURLTransport = StubHTTPTransport()
    let invalidURLModel = GeminiInteractionsModel(
      baseURL: invalidURL,
      modelID: "gemini-3-flash",
      authentication: .apiKey("gm-key"),
      transport: invalidURLTransport,
    )
    let invalidURLSession = LanguageModelSession(model: invalidURLModel)
    do {
      _ = try await invalidURLSession.respond(to: Prompt("Hello"))
      Issue.record("Expected RemoteModelError.incompatibleEndpoint for invalid baseURL")
    } catch let error as RemoteModelError {
      if case .incompatibleEndpoint(let statusCode, _, _) = error {
        #expect(statusCode == nil)
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
      }
    } catch {
      Issue.record("Expected RemoteModelError, got \(error)")
    }
    #expect(invalidURLTransport.recordedRequests.isEmpty)

    for blankModelID in ["", "   \n\t  "] {
      let transport = StubHTTPTransport()
      let model = GeminiInteractionsModel(
        baseURL: GeminiInteractionsModel.defaultBaseURL,
        modelID: blankModelID,
        authentication: .apiKey("gm-key"),
        transport: transport,
      )
      let session = LanguageModelSession(model: model)
      do {
        _ = try await session.respond(to: Prompt("Hello"))
        Issue.record("Expected RemoteModelError.incompatibleEndpoint for blank modelID")
      } catch let error as RemoteModelError {
        if case .incompatibleEndpoint(let statusCode, _, _) = error {
          #expect(statusCode == nil)
        } else {
          Issue.record("Expected incompatibleEndpoint, got \(error)")
        }
      } catch {
        Issue.record("Expected RemoteModelError, got \(error)")
      }
      #expect(transport.recordedRequests.isEmpty)
    }
  }

  @Test("Default options enforce stateless v1beta safe defaults and keyless Codable configuration")
  func defaultsAndKeylessConfiguration() throws {
    let options = GeminiInteractionsOptions.default
    #expect(options == GeminiInteractionsOptions())
    #expect(options.apiVersion == .v1beta)
    #expect(options.storagePolicy == .notStored)
    #expect(options.cacheControl == .providerDefault)
    #expect(options.thinkingLevel == nil)
    #expect(options.thinkingSummaries == .auto)
    #expect(options.imageResolution == .providerDefault)
    #expect(options.maxContinuations == 4)
    #expect(options.replaysPriorTurnReasoning == false)
    #expect(options.sendsDeprecatedSamplingParameters == false)
    #expect(options.streamsFunctionCallArguments == false)
    #expect(options.schemaEncoding == .strict)
    #expect(options.extraHeaders.isEmpty)
    #expect(options.requestTimeout == .seconds(120))
    #expect(options.sseIdleTimeout == .seconds(60))
    #expect(options.pdfAttachments == nil)

    // Clamping and nil normalization hold across init, mutation (didSet), and Codable decoding.
    var mutated = GeminiInteractionsOptions(
      maxContinuations: -3,
      requestTimeout: .seconds(-5),
      sseIdleTimeout: .zero,
    )
    #expect(mutated.maxContinuations == 0)
    #expect(mutated.requestTimeout == .zero)
    #expect(mutated.sseIdleTimeout == nil)
    mutated.maxContinuations = -7
    mutated.requestTimeout = .seconds(-1)
    mutated.sseIdleTimeout = .milliseconds(-10)
    #expect(mutated.maxContinuations == 0)
    #expect(mutated.requestTimeout == .zero)
    #expect(mutated.sseIdleTimeout == nil)
    var decodedJSON = try JSONObject.parse(try JSONEncoder().encode(options))
    decodedJSON["maxContinuations"] = .integer(-4)
    decodedJSON["requestTimeout"] = try JSONValue.parse(try JSONEncoder().encode(Duration.seconds(-5)))
    decodedJSON["sseIdleTimeout"] = try JSONValue.parse(try JSONEncoder().encode(Duration.zero))
    let decodedSanitized = try JSONDecoder().decode(GeminiInteractionsOptions.self, from: decodedJSON.encodedData())
    #expect(decodedSanitized.maxContinuations == 0)
    #expect(decodedSanitized.requestTimeout == .zero)
    #expect(decodedSanitized.sseIdleTimeout == nil)
    decodedJSON["sseIdleTimeout"] = try JSONValue.parse(try JSONEncoder().encode(Duration.milliseconds(-10)))
    let decodedNegIdle = try JSONDecoder().decode(GeminiInteractionsOptions.self, from: decodedJSON.encodedData())
    #expect(decodedNegIdle.sseIdleTimeout == nil)

    // Round-trip nil sseIdleTimeout (omitted key) and explicit JSON null.
    let nilIdleEncoded = try JSONEncoder().encode(GeminiInteractionsOptions(sseIdleTimeout: nil))
    #expect(try JSONDecoder().decode(GeminiInteractionsOptions.self, from: nilIdleEncoded).sseIdleTimeout == nil)
    decodedJSON["sseIdleTimeout"] = .null
    #expect(
      try JSONDecoder().decode(GeminiInteractionsOptions.self, from: decodedJSON.encodedData()).sseIdleTimeout == nil
    )
    #expect(GeminiInteractionsModel.defaultBaseURL.absoluteString == "https://generativelanguage.googleapis.com")
    #expect(GeminiInteractionsModel.defaultCapabilities.contains(.vision))
    #expect(GeminiInteractionsModel.defaultCapabilities.contains(.guidedGeneration))
    #expect(GeminiInteractionsModel.defaultCapabilities.contains(.reasoning))
    #expect(GeminiInteractionsModel.defaultCapabilities.contains(.toolCalling))

    let customOptions = GeminiInteractionsOptions(extraHeaders: ["X-Trace-ID": "trace-1"])
    let modelA = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-2.5-flash",
      authentication: .apiKey("secret-key-A"),
      options: customOptions,
    )
    let modelB = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-2.5-flash",
      authentication: .apiKey("secret-key-B"),
      options: customOptions,
    )
    #expect(modelA.baseURL == GeminiInteractionsModel.defaultBaseURL)
    #expect(modelA.modelID == "gemini-2.5-flash")
    #expect(modelA.options == customOptions)
    #expect(modelA.capabilities.contains(.vision))
    #expect(modelA.capabilities.contains(.guidedGeneration))
    #expect(modelA.capabilities.contains(.reasoning))
    #expect(modelA.capabilities.contains(.toolCalling))

    let differentModel = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-2.5-pro",
      authentication: .apiKey("secret-key-A"),
      options: customOptions,
    )
    // Configuration is an opaque keyless Hashable value, so identical endpoints/models/options
    // compare equal regardless of the authentication credentials attached to the Model.
    #expect(modelA.executorConfiguration == modelB.executorConfiguration)
    #expect(modelA.executorConfiguration.hashValue == modelB.executorConfiguration.hashValue)
    #expect(modelA.executorConfiguration != differentModel.executorConfiguration)

    let encodedOptions = try JSONEncoder().encode(modelA.options)
    let decodedOptions = try JSONDecoder().decode(GeminiInteractionsOptions.self, from: encodedOptions)
    #expect(decodedOptions == customOptions)
    #expect(decodedOptions.extraHeaders == ["X-Trace-ID": "trace-1"])

    // Legacy JSON missing `pdfAttachments` or encoding `null` decodes cleanly as `nil`.
    try assertLegacyPDFAttachmentsDecoding(
      defaultOptions: options,
      withPDFOptions: GeminiInteractionsOptions(pdfAttachments: PDFAttachmentOptions(maxTotalBytes: 2048)),
      extractPDF: \.pdfAttachments,
      expectedRoundTripped: PDFAttachmentOptions(maxTotalBytes: 2048),
    )
  }
}
