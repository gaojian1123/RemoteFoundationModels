# ``RemoteFoundationModels``

@Metadata {
  @PageImage(
    purpose: icon,
    source: "icon",
    alt: "RemoteFoundationModels icon"
  )
  @PageImage(
    purpose: card,
    source: "icon",
    alt: "RemoteFoundationModels icon"
  )
}

Apple `FoundationModels` adapters for official OpenAI and Google Gemini inference protocols, plus OpenRouter, DeepSeek, Ollama, vLLM, and custom OpenAI-compatible gateways.

## Overview

`RemoteFoundationModels` bridges Apple's OS 27 `FoundationModels` (`LanguageModel` and `LanguageModelExecutor`) to official OpenAI and Google Gemini inference APIs—as well as OpenRouter, DeepSeek, Ollama, vLLM, and custom OpenAI-compatible gateways—across iOS, macOS, tvOS, visionOS, and watchOS without importing `UIKit` or `AppKit`.

Three concrete, non-generic protocol adapters conform directly to `LanguageModel` and plug into `LanguageModelSession` for text streaming, tool calling, `@Generable` structured output, reasoning, and native image attachments. On OS 27.2+ with the Xcode 27.2+ SDK, each adapter's ``ModelSupport`` preset declares file inputs (including UTF-8 text and PDF) and data outputs. See <doc:DataEntriesAndHostedTools> for the media, citations, and hosted-tool results each adapter can deliver.

- ``OpenAIResponsesModel`` for the official OpenAI Responses API, OpenRouter Responses, DeepSeek, Ollama, vLLM, and compatible stateless Responses gateways.
- ``OpenAIChatCompletionsModel`` for the official OpenAI Chat Completions API, OpenRouter Chat, DeepSeek, Ollama, vLLM, and compatible Chat gateways.
- ``GeminiInteractionsModel`` for the native Google Gemini Interactions `steps` SSE protocol.

### Quick Start

```swift
import FoundationModels
import RemoteFoundationModels

let openAI = RemoteEndpoint.openAI(authentication: .apiKey(apiKey))
let model = openAI.responsesModel(id: "gpt-6.2-sol")

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Explain Swift structured concurrency."))
```

Use ``GeminiInteractionsModel`` with Google's native Interactions endpoint:

```swift
import FoundationModels
import RemoteFoundationModels

let gemini = RemoteEndpoint.gemini(authentication: .apiKey(geminiKey))
let model = gemini.interactionsModel(id: "gemini-3.5-flash-lite")

let session = LanguageModelSession(model: model)
for try await snapshot in session.streamResponse(to: Prompt("Write a haiku about Swift.")) {
  print(snapshot.content)
}
```

Use ``OpenRouterEndpoint`` or built-in gateway presets (`DeepSeekEndpoint`, `OllamaEndpoint`, `VLLMEndpoint`) with the same concrete OpenAI model types:

```swift
import RemoteFoundationModels

let openRouter = RemoteEndpoint.openRouter(
  authentication: .apiKey(openRouterKey),
  referer: "https://myapp.example",
  title: "MyApp"
)
let routed = openRouter.responsesModel(
  id: OpenRouter.RoutingVariant.nitro.applying(to: "openai/gpt-6.2-sol")
) {
  $0.openRouter.provider = .init(zdr: true, sort: .latency)
}
```

## Topics

### Guides

- <doc:ChoosingAProtocol>
- <doc:StructuredOutputAndTools>
- <doc:DataEntriesAndHostedTools>
- <doc:ImageAndFileAttachments>
- <doc:AuthenticationAndTransport>
- <doc:ErrorHandlingAndRetries>
- <doc:OpenRouterGuide>
- <doc:ThirdPartyGateways>

### 简体中文

- <doc:ChineseGuide>
- <doc:ChineseGatewayGuide>

### Endpoints and Model Discovery

- ``RemoteEndpoint``
- ``OpenAIEndpoint``
- ``GeminiEndpoint``
- ``OpenAICompatibleAPI``
- ``OpenAIAPI``
- ``GeminiAPI``
- ``GeminiAPIVersion``
- ``OpenRouterAPI``
- ``OpenRouterEndpoint``
- ``DeepSeekAPI``
- ``DeepSeekEndpoint``
- ``OllamaAPI``
- ``OllamaEndpoint``
- ``VLLMAPI``
- ``VLLMEndpoint``
- ``RemoteAuthentication``
- ``DiscoveredModel``

### Language Models and Executors

- ``OpenAIChatCompletionsModel``
- ``OpenAIChatCompletionsModel/Executor``
- ``OpenAIResponsesModel``
- ``OpenAIResponsesModel/Executor``
- ``GeminiInteractionsModel``
- ``GeminiInteractionsModel/Executor``
- ``ModelSupport``
- ``RemoteModelOptions``
- ``RemoteModelConfigurable``
- ``RemoteModelConfiguration``

### Shared Inference Policies

- ``ExecutionPolicy``
- ``ReasoningReplayScope``
- ``TurnOverride``

### OpenAI Options

- ``OpenAIModelOptions``
- ``OpenAIChatCompletionsModel/Options``
- ``OpenAIChatCompletionsModel/AudioOutput``
- ``OpenAIChatCompletionsModel/AudioReplay``
- ``OpenAIChatCompletionsModel/WebSearchOptions``
- ``OpenAIChatCompletionsModel/TurnControls``
- ``OpenAIResponsesModel/Options``
- ``OpenAIResponsesModel/HostedTool``
- ``OpenAIResponsesModel/HostedToolKind``
- ``OpenAIResponsesModel/TurnControls``
- ``UserLocation``
- ``OpenAIStructuredOutput``
- ``OpenAIJSONSchemaOptions``
- ``OpenAIToolOptions``

### OpenRouter Routing and Metadata

- ``OpenRouter``
- ``OpenRouter/Region``
- ``OpenRouter/ModelConfiguration``
- ``OpenRouter/Options``
- ``OpenRouter/Options/ReasoningReplay``
- ``OpenRouter/ProviderPreferences``
- ``OpenRouter/ProviderPreferences/DataCollection``
- ``OpenRouter/ProviderPreferences/Quantization``
- ``OpenRouter/ProviderPreferences/Sort``
- ``OpenRouter/ProviderPreferences/Sort/Strategy``
- ``OpenRouter/ProviderPreferences/Sort/Partition``
- ``OpenRouter/PerformanceThreshold``
- ``OpenRouter/PercentileCutoffs``
- ``OpenRouter/MaxPrice``
- ``OpenRouter/RoutingVariant``
- ``OpenRouter/Router``
- ``OpenRouter/ResponseMetadata``
- ``OpenRouter/ResponseMetadataObserver``

### Third-Party Gateway Options and Presets

- ``CompatibleModelConfiguration``
- ``OpenAICompatibleSchemaOptions``
- ``OpenAICompatibleSchemaOptions/ConstraintEncoding``
- ``OpenAIChatCompletionsModel/CompatibleOptions``
- ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningDialect``
- ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningReplay``
- ``OpenAIResponsesModel/CompatibleOptions``

### Gemini Options

- ``GeminiInteractionsModel/Options``
- ``GeminiInteractionsModel/HostedTool``
- ``GeminiInteractionsModel/HostedToolKind``
- ``GeminiInteractionsModel/ResponseFormat``
- ``GeminiInteractionsModel/SpeechConfig``
- ``GeminiInteractionsModel/MediaReplay``
- ``GeminiInteractionsModel/TurnControls``
- ``GeminiInteractionsModel/ThinkingSummaries``
- ``GeminiInteractionsModel/ImageResolution``
- ``GeminiInteractionsModel/CacheWrites``
- ``GeminiInteractionsModel/FunctionCallArguments``

### Data Entries and Outputs (OS 27.2+)

- ``GeneratedImage``
- ``GeneratedAudio``
- ``ResponseCitations``
- ``HostedToolOutput``
- ``FileSearchAttributeValue``
- ``DataEntryDecodingError``
- ``ModelSupport/DataOutput``
- ``ModelSupport/ImageOutputFormat``
- ``ModelSupport/AudioOutputFormat``
- ``UniformTypeIdentifiers/UTType/remoteLinearPCM``
- ``UniformTypeIdentifiers/UTType/remoteResponseCitations``
- ``UniformTypeIdentifiers/UTType/remoteHostedToolOutput``

### Image, Audio, and File Attachments

- ``ImageEncoding``
- ``ImageEncoding/Format``
- ``ImageEncodingError``
- ``PromptFile``
- ``ModelSupport/FileInput``
- ``ModelSupport/DocumentFormat``
- ``ModelSupport/AudioInputFormat``

### HTTP Transport

- ``HTTPTransport``
- ``HTTPTransports``
- ``HTTPRequest``
- ``HTTPResponse``
- ``HTTPHeaders``

### Usage, Errors and Retries

- ``RemoteTokenUsage``
- ``TokenUsageObserver``
- ``RemoteModelError``
- ``RetryPolicy``
