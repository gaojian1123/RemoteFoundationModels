import Foundation
import FoundationModels
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("GeminiInteractions Configuration & URL Normalization")
struct GeminiInteractionsConfigurationTests {
  @Test("Resolves interactions endpoint URLs without duplicating version segments or /interactions")
  func resolvesInteractionsURLs() throws {
    let cases: [(base: String, version: GeminiInteractionsAPIVersion, expected: String)] = [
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
        modelID: "gemini-3-flash",
        baseURL: baseURL,
        authentication: .apiKey("gm-key"),
        options: GeminiInteractionsOptions(apiVersion: testCase.version),
      )
      #expect(model.endpointURL.absoluteString == testCase.expected)
    }
  }

  @Test("Executor init fails fast on invalid baseURL schemes or missing hosts")
  func executorInitValidatesBaseURL() throws {
    let invalidURLs = [
      "ftp://generativelanguage.googleapis.com",
      "https:///v1beta",
      "v1beta/interactions",
    ]

    for raw in invalidURLs {
      let url = try #require(URL(string: raw))
      let config = GeminiInteractionsExecutor.Configuration(baseURL: url)
      do {
        _ = try GeminiInteractionsExecutor(configuration: config)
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
  }

  @Test("Respond rejects invalid baseURL and blank modelID before issuing any network request")
  func respondValidatesBaseURLAndModelID() async throws {
    let invalidURL = try #require(URL(string: "ftp://generativelanguage.googleapis.com"))
    let invalidURLTransport = StubHTTPTransport()
    let invalidURLModel = GeminiInteractionsModel(
      modelID: "gemini-3-flash",
      baseURL: invalidURL,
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

  @Test("Default options enforce stateless v1beta safe defaults and keyless Hashable configuration")
  func defaultsAndKeylessConfiguration() throws {
    let options = GeminiInteractionsOptions()
    #expect(options.apiVersion == .v1beta)
    #expect(options.storagePolicy == .notStored)
    #expect(options.cacheControl == .providerDefault)
    #expect(options.thinkingLevel == nil)
    #expect(options.thinkingSummaries == .auto)
    #expect(options.imageResolution == .providerDefault)
    #expect(options.maxContinuations == 4)
    #expect(options.replaysPriorTurnReasoning == false)
    #expect(options.sendsDeprecatedSamplingParameters == false)
    #expect(options.streamFunctionCallArguments == false)
    #expect(options.pdfAttachments == nil)

    let modelA = GeminiInteractionsModel(
      modelID: "gemini-2.5-flash",
      authentication: .apiKey("secret-key-A"),
    )
    let modelB = GeminiInteractionsModel(
      modelID: "gemini-2.5-flash",
      authentication: .apiKey("secret-key-B"),
    )
    // Configuration is strictly keyless, so identical endpoints/options compare equal
    // regardless of the authentication credentials attached to the Model.
    #expect(modelA.executorConfiguration == modelB.executorConfiguration)
    #expect(modelA.executorConfiguration.hashValue == modelB.executorConfiguration.hashValue)

    let encoded = try JSONEncoder().encode(modelA.executorConfiguration)
    let encodedString = String(decoding: encoded, as: UTF8.self)
    #expect(!encodedString.contains("secret-key"))

    let decoded = try JSONDecoder().decode(GeminiInteractionsExecutor.Configuration.self, from: encoded)
    #expect(decoded == modelA.executorConfiguration)

    // Legacy JSON missing `pdfAttachments` or encoding `null` decodes cleanly as `nil`.
    let encodedOptions = try JSONEncoder().encode(options)
    var optionsObj = try JSONObject.parse(encodedOptions)
    optionsObj.removeValue(forKey: "pdfAttachments")
    let decodedMissing = try JSONDecoder().decode(GeminiInteractionsOptions.self, from: optionsObj.encodedData())
    #expect(decodedMissing.pdfAttachments == nil)

    optionsObj["pdfAttachments"] = .null
    let decodedNull = try JSONDecoder().decode(GeminiInteractionsOptions.self, from: optionsObj.encodedData())
    #expect(decodedNull.pdfAttachments == nil)

    let enabledOptions = GeminiInteractionsOptions(pdfAttachments: PDFAttachmentOptions(maxTotalBytes: 2048))
    let decodedEnabled = try JSONDecoder().decode(
      GeminiInteractionsOptions.self,
      from: try JSONEncoder().encode(enabledOptions),
    )
    #expect(decodedEnabled.pdfAttachments == PDFAttachmentOptions(maxTotalBytes: 2048))
  }
}
