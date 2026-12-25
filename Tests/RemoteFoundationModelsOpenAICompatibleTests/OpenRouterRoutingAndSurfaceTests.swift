import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Testing

@Suite("OpenRouter routing variants, router aliases, model factories, and keyless identity")
struct OpenRouterRoutingAndSurfaceTests {
  @Test("Routing variant helpers and router aliases compose model identifiers cleanly and send exact wire model IDs")
  func routingVariantsAndRouterAliases() async throws {
    #expect(OpenRouterRoutingVariant.nitro.suffix == ":nitro")
    #expect(OpenRouterRoutingVariant.floor.suffix == ":floor")
    #expect(OpenRouterRoutingVariant.exacto.suffix == ":exacto")
    #expect(OpenRouterRouter.auto.modelID == "openrouter/auto")
    #expect(OpenRouterRouter.free.modelID == "openrouter/free")
    #expect(OpenRouterModelID.auto == "openrouter/auto")
    #expect(OpenRouterModelID.free == "openrouter/free")

    #expect(OpenRouterRoutingVariant.nitro.applying(to: "openai/gpt-5.2") == "openai/gpt-5.2:nitro")
    #expect(OpenRouterModelID.applying(.floor, to: "anthropic/claude-sonnet-4") == "anthropic/claude-sonnet-4:floor")
    #expect(
      OpenRouterModelID.applying(.exacto, to: "meta-llama/llama-3.3-70b-instruct:free")
        == "meta-llama/llama-3.3-70b-instruct:free:exacto"
    )
    #expect(
      OpenRouterModelID.applying([.nitro, .exacto], to: "openai/gpt-5.2")
        == "openai/gpt-5.2:nitro:exacto"
    )
    #expect(
      OpenRouterModelID.applying(.nitro, to: "openai/gpt-5.2:nitro")
        == "openai/gpt-5.2:nitro"
    )
    #expect(
      OpenRouterModelID.applying(.nitro, to: "openai/gpt-5.2:nitro:exacto")
        == "openai/gpt-5.2:exacto:nitro"
    )
    #expect(OpenRouterRouter.auto.with(.nitro) == "openrouter/auto:nitro")
    #expect(OpenRouterRouter.free.with(variants: [.floor, .exacto]) == "openrouter/free:floor:exacto")
    #expect(OpenRouterModelID.applying(.nitro, to: "   ") == "")

    let chatBody = #"{"choices":[{"message":{"content":"Hi from nitro"},"finish_reason":"stop"}]}"#
    let responsesSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_or_1","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Hi from auto"}]}],"usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}}

      """
    let transport = StubHTTPTransport([
      .json(body: chatBody),
      .stream(chunks: [Data(responsesSSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-test"),
      referer: "https://app.example.test",
      title: "Routing Demo",
      transport: transport,
    )

    let chatModel = OpenAIChatCompletionsModel.openRouter(
      id: OpenRouterModelID.applying(.nitro, to: "openai/gpt-5.2"),
      endpoint: endpoint,
    )
    let chatReply = try await LanguageModelSession(model: chatModel).respond(to: "Ping")
    #expect(chatReply.content == "Hi from nitro")

    let responsesModel = OpenAIResponsesModel.openRouter(
      id: OpenRouterRouter.auto.modelID,
      endpoint: endpoint,
    )
    let responsesReply = try await LanguageModelSession(model: responsesModel).respond(to: "Ping")
    #expect(responsesReply.content == "Hi from auto")

    let chatReq = transport.recordedRequests[0]
    #expect(chatReq.url.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
    #expect(chatReq.headers["HTTP-Referer"] == "https://app.example.test")
    #expect(chatReq.headers["X-OpenRouter-Title"] == "Routing Demo")
    let chatJSON = try TestJSON.parse(try #require(chatReq.body))
    #expect(chatJSON["model"] == .string("openai/gpt-5.2:nitro"))
    #expect(chatJSON["provider"] == nil)
    #expect(chatJSON["models"] == nil)
    #expect(chatJSON["fallbacks"] == nil)

    let responsesReq = transport.recordedRequests[1]
    #expect(responsesReq.url.absoluteString == "https://openrouter.ai/api/v1/responses")
    #expect(responsesReq.headers["HTTP-Referer"] == "https://app.example.test")
    #expect(responsesReq.headers["X-OpenRouter-Title"] == "Routing Demo")
    let responsesJSON = try TestJSON.parse(try #require(responsesReq.body))
    #expect(responsesJSON["model"] == .string("openrouter/auto"))
    #expect(responsesJSON["store"] == .bool(false))
    #expect(responsesJSON["provider"] == nil)
    #expect(responsesJSON["models"] == nil)
    #expect(responsesJSON["fallbacks"] == nil)
  }

  @Test("Concrete non-generic .openRouter factories expose isolated read-back accessors and keyless identity")
  func nonGenericInteropReadBackAndKeylessIdentity() throws {
    let endpointA = RemoteEndpoint.openRouter(
      authentication: .apiKey("secret-a"),
      referer: "https://a.example.test",
      title: "App A",
      extraHeaders: ["X-Trace": "a"],
    )
    let endpointB = RemoteEndpoint.openRouter(
      authentication: .apiKey("secret-b"),
      referer: "https://b.example.test",
      title: "App B",
      extraHeaders: ["X-Trace": "b"],
      transport: StubHTTPTransport(),
    )
    let euEndpoint = RemoteEndpoint.openRouter(
      region: .eu,
      authentication: .apiKey("secret-a"),
    )

    let officialChat = OpenAIChatCompletionsModel(id: "openai/gpt-5.2", endpoint: endpointA)
    let compatibleChat = OpenAIChatCompletionsModel.compatible(id: "openai/gpt-5.2", endpoint: endpointA)
    let openRouterChatA = OpenAIChatCompletionsModel.openRouter(
      id: "openai/gpt-5.2",
      endpoint: endpointA,
      tokenUsageObserver: { _ in },
    )
    let openRouterChatB = OpenAIChatCompletionsModel.openRouter(
      id: "openai/gpt-5.2",
      endpoint: endpointB,
    )
    let openRouterChatEU = OpenAIChatCompletionsModel.openRouter(
      id: "openai/gpt-5.2",
      endpoint: euEndpoint,
    )

    let allChatModels: [OpenAIChatCompletionsModel] = [officialChat, compatibleChat, openRouterChatA]
    #expect(allChatModels.count == 3)
    #expect(officialChat.openRouterOptions == nil)
    #expect(compatibleChat.openRouterOptions == nil)
    #expect(openRouterChatA.openRouterOptions == .default)
    #expect(openRouterChatA.compatibleOptions == nil)

    #expect(openRouterChatA.executorConfiguration == openRouterChatB.executorConfiguration)
    #expect(Set([openRouterChatA.executorConfiguration, openRouterChatB.executorConfiguration]).count == 1)
    #expect(openRouterChatA.executorConfiguration != officialChat.executorConfiguration)
    #expect(openRouterChatA.executorConfiguration != compatibleChat.executorConfiguration)
    #expect(openRouterChatA.executorConfiguration != openRouterChatEU.executorConfiguration)

    let officialResponses = OpenAIResponsesModel(id: "openai/gpt-5.2", endpoint: endpointA)
    let compatibleResponses = OpenAIResponsesModel.compatible(id: "openai/gpt-5.2", endpoint: endpointA)
    let openRouterResponsesA = OpenAIResponsesModel.openRouter(
      id: "openai/gpt-5.2",
      endpoint: endpointA,
      tokenUsageObserver: { _ in },
    )
    let openRouterResponsesB = OpenAIResponsesModel.openRouter(
      id: "openai/gpt-5.2",
      endpoint: endpointB,
    )
    let openRouterResponsesEU = OpenAIResponsesModel.openRouter(
      id: "openai/gpt-5.2",
      endpoint: euEndpoint,
    )

    let allResponsesModels: [OpenAIResponsesModel] = [officialResponses, compatibleResponses, openRouterResponsesA]
    #expect(allResponsesModels.count == 3)
    #expect(officialResponses.openRouterOptions == nil)
    #expect(compatibleResponses.openRouterOptions == nil)
    #expect(openRouterResponsesA.openRouterOptions == .default)
    #expect(openRouterResponsesA.compatibleOptions == nil)

    #expect(openRouterResponsesA.executorConfiguration == openRouterResponsesB.executorConfiguration)
    #expect(Set([openRouterResponsesA.executorConfiguration, openRouterResponsesB.executorConfiguration]).count == 1)
    #expect(openRouterResponsesA.executorConfiguration != officialResponses.executorConfiguration)
    #expect(openRouterResponsesA.executorConfiguration != compatibleResponses.executorConfiguration)
    #expect(openRouterResponsesA.executorConfiguration != openRouterResponsesEU.executorConfiguration)
  }
}
