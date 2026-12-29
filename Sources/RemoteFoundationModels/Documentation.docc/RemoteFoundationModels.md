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

Apple `FoundationModels` adapters for official OpenAI and Google Gemini inference protocols, model discovery, images, and file inputs.

## Overview

`RemoteFoundationModels` bridges Apple's OS 27 `FoundationModels` (`LanguageModel` and `LanguageModelExecutor`) to official OpenAI and Google Gemini inference APIs—and reverse proxies serving those official wire contracts—across iOS, macOS, tvOS, visionOS, and watchOS without importing `UIKit` or `AppKit`.

Three protocol adapters conform directly to `LanguageModel` and plug into `LanguageModelSession` for text streaming, tool calling, `@Generable` structured output, reasoning, and native image attachments. On OS 27.2+, each adapter provides a file input preset that includes UTF-8 text files and PDFs. Pass ``ModelSupport`` to customize it for your model and endpoint.

- ``OpenAIResponsesModel`` for the official OpenAI Responses API with stateless encrypted reasoning continuity and hosted tools.
- ``OpenAIChatCompletionsModel`` for the official OpenAI Chat Completions API.
- ``GeminiInteractionsModel`` for the native Google Gemini Interactions `steps` SSE protocol.

> Tip: To connect to OpenRouter, DeepSeek, Ollama, vLLM, Meta Responses, Gemini's OpenAI-compatible route, or other third-party gateways with non-official wire variations, add the opt-in `RemoteFoundationModelsOpenAICompatible` library product. It adds typed vendor endpoints (`OpenRouterEndpoint`, `DeepSeekEndpoint`, `OllamaEndpoint`, `VLLMEndpoint`) and explicit wire variations while returning the exact same concrete ``OpenAIResponsesModel`` and ``OpenAIChatCompletionsModel`` types alongside all shared core types. Endpoints serving the official OpenAI v1 wire contract (such as Azure OpenAI v1 `/openai/v1` or corporate reverse proxies) work directly with ``RemoteEndpoint/openAI(baseURL:authentication:extraHeaders:transport:)`` in `RemoteFoundationModels`.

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

## Topics

### Guides

- <doc:ChoosingAProtocol>
- <doc:StructuredOutputAndTools>
- <doc:DataEntriesAndHostedTools>
- <doc:ImageAndFileAttachments>
- <doc:AuthenticationAndTransport>
- <doc:ErrorHandlingAndRetries>

### 简体中文

- <doc:ChineseGuide>

### Endpoints and Model Discovery

- ``RemoteEndpoint``
- ``OpenAIEndpoint``
- ``GeminiEndpoint``
- ``OpenAICompatibleAPI``
- ``OpenAICompatible``
- ``GeminiNative``
- ``GeminiAPIVersion``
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
- ``RemoteModelConfiguration``

### Shared Inference Policies

- ``ExecutionPolicy``
- ``ReasoningReplayScope``

### OpenAI Options

- ``OpenAIChatCompletionsModel/Options``
- ``OpenAIChatCompletionsModel/AudioOutput``
- ``OpenAIChatCompletionsModel/AudioReplay``
- ``OpenAIChatCompletionsModel/WebSearchOptions``
- ``OpenAIChatCompletionsModel/TurnControls``
- ``OpenAIResponsesModel/Options``
- ``OpenAIResponsesModel/HostedTool``
- ``OpenAIResponsesModel/HostedToolKind``
- ``OpenAIResponsesModel/TurnControls``
- ``OpenAIStructuredOutput``
- ``OpenAIJSONSchemaOptions``
- ``OpenAIToolOptions``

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
- ``DataEntryDecodingError``
- ``ModelSupport/DataOutput``
- ``ModelSupport/ImageOutputFormat``
- ``ModelSupport/AudioOutputFormat``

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
