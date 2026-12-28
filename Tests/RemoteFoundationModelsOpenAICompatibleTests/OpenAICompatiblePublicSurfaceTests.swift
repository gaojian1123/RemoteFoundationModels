import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import Testing

private struct SurfaceTransport: HTTPTransport {
  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    HTTPResponse(
      statusCode: 200,
      headers: HTTPHeaders(["Content-Type": "application/json"]),
      finalURL: request.url,
      chunks: AsyncThrowingStream {
        $0.yield(Data(#"{"data":[{"id":"gateway-model"}]}"#.utf8))
        $0.finish()
      },
    )
  }
}

@Suite("RemoteFoundationModelsOpenAICompatible single-import public surface")
struct OpenAICompatiblePublicSurfaceTests {
  @Test("Single import exposes shared core types, official OpenAI models, and non-generic interop")
  func singleImportAndNonGenericInterop() async throws {
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://gateway.example.test/v1")),
      authentication: .none,
      transport: SurfaceTransport(),
    )
    let discovered = try await endpoint.listModels(requestTimeout: .seconds(15), retryPolicy: .disabled)
    let modelID = try #require(discovered.first?.id)
    #expect(modelID == "gateway-model")

    let officialChat = OpenAIChatCompletionsModel(id: modelID, endpoint: endpoint)
    let compatibleChat = OpenAIChatCompletionsModel.compatible(
      id: modelID,
      endpoint: endpoint,
      compatible: .init(usesLegacyMaxTokens: true, includesStreamUsage: false, extractsTaggedReasoning: true),
    )
    let chatModels: [OpenAIChatCompletionsModel] = [officialChat, compatibleChat]
    #expect(chatModels.count == 2)
    #expect(chatModels[0].compatibleOptions == nil)
    #expect(
      chatModels[1].compatibleOptions
        == .init(usesLegacyMaxTokens: true, includesStreamUsage: false, extractsTaggedReasoning: true))

    let officialResponses = OpenAIResponsesModel(id: modelID, endpoint: endpoint)
    let compatibleResponses = OpenAIResponsesModel.compatible(
      id: modelID,
      endpoint: endpoint,
      compatible: .init(
        requestsEncryptedReasoning: true,
        schema: .init(outputConstraintEncoding: .descriptionHints, wrapsNonObjectRoots: false),
      ),
    )
    let responsesModels: [OpenAIResponsesModel] = [officialResponses, compatibleResponses]
    #expect(responsesModels.count == 2)
    #expect(responsesModels[0].compatibleOptions == nil)
    #expect(
      responsesModels[1].compatibleOptions
        == .init(
          requestsEncryptedReasoning: true,
          schema: .init(outputConstraintEncoding: .descriptionHints, wrapsNonObjectRoots: false),
        ))
  }

  @Test(
    "Keyless Executor.Configuration distinguishes official and compatible variants while excluding secrets and observers"
  )
  func keylessExecutorConfigurationIdentity() throws {
    let url = try #require(URL(string: "https://gateway.example.test/v1"))
    let firstEndpoint = try RemoteEndpoint.openAI(
      baseURL: url,
      authentication: .apiKey("secret-a"),
      extraHeaders: ["X-Tenant": "a"],
    )
    let secondEndpoint = try RemoteEndpoint.openAI(
      baseURL: url,
      authentication: .headers { ["api-key": "secret-b"] },
      extraHeaders: ["X-Tenant": "b"],
      transport: SurfaceTransport(),
    )

    let chatOfficial = OpenAIChatCompletionsModel(id: "m", endpoint: firstEndpoint)
    let chatDefaultA = OpenAIChatCompletionsModel.compatible(
      id: "m",
      endpoint: firstEndpoint,
      tokenUsageObserver: { _ in },
    )
    let chatDefaultB = OpenAIChatCompletionsModel.compatible(
      id: "m",
      endpoint: secondEndpoint,
    )
    #expect(chatDefaultA.executorConfiguration == chatDefaultB.executorConfiguration)
    #expect(Set([chatDefaultA.executorConfiguration, chatDefaultB.executorConfiguration]).count == 1)
    #expect(chatOfficial.executorConfiguration != chatDefaultA.executorConfiguration)

    let chatVariants: [OpenAIChatCompletionsModel.CompatibleOptions] = [
      .default,
      .init(usesLegacyMaxTokens: true),
      .init(includesStreamUsage: false),
      .init(extractsTaggedReasoning: true),
      .init(reasoningReplay: .disabled),
      .init(reasoningReplay: .replay(scope: .allTurns, dialect: .reasoningContent)),
      .init(reasoningReplay: .replay(dialect: .reasoning)),
      .init(reasoningReplay: .replay(dialect: .googleThoughtSignature)),
      .init(schema: .init(outputConstraintEncoding: .descriptionHints)),
      .init(schema: .init(toolConstraintEncoding: .descriptionHints)),
      .init(schema: .init(wrapsNonObjectRoots: false)),
    ]
    let chatConfigs =
      [chatOfficial.executorConfiguration]
      + chatVariants.map {
        OpenAIChatCompletionsModel.compatible(id: "m", endpoint: firstEndpoint, compatible: $0).executorConfiguration
      }
    #expect(Set(chatConfigs).count == chatVariants.count + 1)

    let responsesOfficial = OpenAIResponsesModel(id: "m", endpoint: firstEndpoint)
    let responsesDefaultA = OpenAIResponsesModel.compatible(
      id: "m",
      endpoint: firstEndpoint,
      tokenUsageObserver: { _ in },
    )
    let responsesDefaultB = OpenAIResponsesModel.compatible(
      id: "m",
      endpoint: secondEndpoint,
    )
    #expect(responsesDefaultA.executorConfiguration == responsesDefaultB.executorConfiguration)
    #expect(Set([responsesDefaultA.executorConfiguration, responsesDefaultB.executorConfiguration]).count == 1)
    #expect(responsesOfficial.executorConfiguration != responsesDefaultA.executorConfiguration)

    let responsesVariants: [OpenAIResponsesModel.CompatibleOptions] = [
      .default,
      .init(requestsEncryptedReasoning: true),
      .init(replaysUnsignedReasoningText: true),
      .init(schema: .init(outputConstraintEncoding: .descriptionHints)),
      .init(schema: .init(toolConstraintEncoding: .descriptionHints)),
      .init(schema: .init(wrapsNonObjectRoots: false)),
    ]
    let responsesConfigs =
      [responsesOfficial.executorConfiguration]
      + responsesVariants.map {
        OpenAIResponsesModel.compatible(id: "m", endpoint: firstEndpoint, compatible: $0).executorConfiguration
      }
    #expect(Set(responsesConfigs).count == responsesVariants.count + 1)
  }
}
