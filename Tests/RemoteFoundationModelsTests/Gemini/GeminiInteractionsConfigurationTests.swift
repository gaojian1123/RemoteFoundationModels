import Foundation
import FoundationModels
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsWire

@Suite("GeminiInteractions Configuration & URL Normalization")
struct GeminiInteractionsConfigurationTests {
    @Test("Resolves interactions endpoint URLs without duplicating version segments or /interactions")
    func resolvesInteractionsURLs() throws {
        let cases: [(base: String, version: String, expected: String)] = [
            (
                "https://generativelanguage.googleapis.com",
                "v1beta",
                "https://generativelanguage.googleapis.com/v1beta/interactions"
            ),
            (
                "https://generativelanguage.googleapis.com/",
                "v1beta",
                "https://generativelanguage.googleapis.com/v1beta/interactions"
            ),
            (
                "https://generativelanguage.googleapis.com/v1beta",
                "v1beta",
                "https://generativelanguage.googleapis.com/v1beta/interactions"
            ),
            (
                "https://generativelanguage.googleapis.com/v1beta/",
                "v1beta",
                "https://generativelanguage.googleapis.com/v1beta/interactions"
            ),
            (
                "https://generativelanguage.googleapis.com/v1",
                "v1beta",
                "https://generativelanguage.googleapis.com/v1/interactions"
            ),
            (
                "https://generativelanguage.googleapis.com",
                "v1",
                "https://generativelanguage.googleapis.com/v1/interactions"
            ),
            (
                "https://generativelanguage.googleapis.com/v1alpha/interactions/",
                "v1beta",
                "https://generativelanguage.googleapis.com/v1alpha/interactions"
            ),
            (
                "https://generativelanguage.googleapis.com/v1beta/interactions",
                "v1beta",
                "https://generativelanguage.googleapis.com/v1beta/interactions"
            ),
            (
                "https://generativelanguage.googleapis.com/v1beta/openai/",
                "v1beta",
                "https://generativelanguage.googleapis.com/v1beta/interactions"
            ),
            (
                "https://proxy.example.com:8443/gemini?foo=bar#frag",
                "v2beta",
                "https://proxy.example.com:8443/gemini/v2beta/interactions"
            ),
            (
                "https://proxy.example.com/custom-stage",
                "custom-stage",
                "https://proxy.example.com/custom-stage/interactions"
            ),
        ]

        for testCase in cases {
            let baseURL = try #require(URL(string: testCase.base))
            let resolved = GeminiInteractionsURLResolver.resolve(baseURL: baseURL, apiVersion: testCase.version)
            #expect(resolved.absoluteString == testCase.expected)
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

        let modelA = GeminiInteractionsModel(
            modelID: "gemini-2.5-flash",
            authentication: .apiKey("secret-key-A")
        )
        let modelB = GeminiInteractionsModel(
            modelID: "gemini-2.5-flash",
            authentication: .apiKey("secret-key-B")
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
    }
}
