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
        "https://proxy.example.com:8443/gemini/v2beta/interactions?foo=bar",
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
        id: "gemini-3-flash",
        endpoint: .init(baseURL: baseURL, authentication: .apiKey("gm-key")),
        options: .init(apiVersion: testCase.version),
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
        id: "gemini-3-flash",
        endpoint: .init(baseURL: url, authentication: .none),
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
        id: blankModelID,
        endpoint: .init(baseURL: RemoteEndpoint.geminiBaseURL, authentication: .none),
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
      id: "gemini-3-flash",
      endpoint: .init(baseURL: invalidURL, authentication: .apiKey("gm-key"), transport: invalidURLTransport),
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
        id: blankModelID,
        endpoint: .init(
          baseURL: RemoteEndpoint.geminiBaseURL,
          authentication: .apiKey("gm-key"),
          transport: transport,
        ),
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

  @Test("Gemini defaults to v1beta and excludes endpoint access settings from executor configuration")
  func defaultsAndKeylessConfiguration() {
    let options = GeminiInteractionsModel.Options.default
    #expect(options == GeminiInteractionsModel.Options())
    #expect(options.apiVersion == .v1beta)
    #expect(options.cacheControl == .providerDefault)
    #expect(options.thinkingSummaries == .auto)
    #expect(options.imageResolution == .providerDefault)
    #expect(options.maxContinuations == 4)
    #expect(options.replaysPriorTurnReasoning == false)
    #expect(options.sendsDeprecatedSamplingParameters == false)
    #expect(options.streamsFunctionCallArguments == false)
    #expect(options.schemaEncoding == .strict)
    #expect(options.requestTimeout == .seconds(120))
    #expect(options.sseIdleTimeout == .seconds(60))
    #expect(options.pdfAttachments == nil)

    // Clamping and nil normalization hold across initialization and mutation.
    var mutated = GeminiInteractionsModel.Options(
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
    #expect(GeminiInteractionsModel.Options(sseIdleTimeout: nil).sseIdleTimeout == nil)

    #expect(RemoteEndpoint.geminiBaseURL.absoluteString == "https://generativelanguage.googleapis.com")
    #expect(GeminiInteractionsModel.defaultCapabilities.contains(.vision))
    #expect(GeminiInteractionsModel.defaultCapabilities.contains(.guidedGeneration))
    #expect(GeminiInteractionsModel.defaultCapabilities.contains(.reasoning))
    #expect(GeminiInteractionsModel.defaultCapabilities.contains(.toolCalling))

    let customOptions = GeminiInteractionsModel.Options(pdfAttachments: .init(maxTotalBytes: 2048))
    let modelA = GeminiInteractionsModel(
      id: "gemini-2.5-flash",
      endpoint: .init(baseURL: RemoteEndpoint.geminiBaseURL, authentication: .apiKey("secret-key-A")),
      options: customOptions,
    )
    let modelB = GeminiInteractionsModel(
      id: "gemini-2.5-flash",
      endpoint: .init(
        baseURL: RemoteEndpoint.geminiBaseURL,
        authentication: .apiKey("secret-key-B"),
        extraHeaders: ["X-Trace-ID": "trace-1"],
        transport: StubHTTPTransport(),
      ),
      options: customOptions,
      tokenUsageObserver: { _ in },
    )
    #expect(modelA.endpoint.baseURL == RemoteEndpoint.geminiBaseURL)
    #expect(modelA.id == "gemini-2.5-flash")
    #expect(modelA.options == customOptions)
    #expect(modelA.capabilities.contains(.vision))
    #expect(modelA.capabilities.contains(.guidedGeneration))
    #expect(modelA.capabilities.contains(.reasoning))
    #expect(modelA.capabilities.contains(.toolCalling))

    let differentModel = GeminiInteractionsModel(
      id: "gemini-2.5-pro",
      endpoint: modelA.endpoint,
      options: customOptions,
    )
    let defaultModel = GeminiInteractionsModel(id: modelA.id, endpoint: modelA.endpoint)
    #expect(modelA.executorConfiguration == modelB.executorConfiguration)
    #expect(modelA.executorConfiguration.hashValue == modelB.executorConfiguration.hashValue)
    #expect(modelA.executorConfiguration != differentModel.executorConfiguration)
    #expect(modelA.executorConfiguration != defaultModel.executorConfiguration)
  }
}
