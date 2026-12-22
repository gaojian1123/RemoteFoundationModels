# ``RemoteFoundationModels``

Apple `FoundationModels` adapters for remote OpenAI and Google Gemini inference protocols, model discovery, images, and opt-in prompt files.

## Overview

`RemoteFoundationModels` bridges Apple's OS 27 `FoundationModels` (`LanguageModel` and `LanguageModelExecutor`) to remote inference servers across iOS, macOS, visionOS, and watchOS without importing `UIKit` or `AppKit`.

Three protocol adapters conform directly to `LanguageModel` and plug into `LanguageModelSession` for text streaming, tool calling, `@Generable` structured output, reasoning, and native image attachments. On OS 27.2+, all three accept opt-in UTF-8 and PDF files. Responses and Gemini Interactions also accept selected Office and OpenDocument formats.

- ``OpenAIChatCompletionsModel`` for OpenAI Chat Completions and OpenAI-compatible gateways.
- ``OpenAIResponsesModel`` for the OpenAI Responses API with stateless encrypted reasoning continuity.
- ``GeminiInteractionsModel`` for the native Google Gemini Interactions `steps` SSE protocol.

### Quick Start

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint.openAI(authentication: .apiKey(apiKey))
let responsesID = "gpt-6.2-sol"
let model = OpenAIResponsesModel(id: responsesID, endpoint: endpoint)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Explain Swift structured concurrency."))
```

Use ``GeminiInteractionsModel`` with Google's native Interactions endpoint:

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint.gemini(authentication: .apiKey(geminiKey))
let model = GeminiInteractionsModel(id: "gemini-3.5-flash-lite", endpoint: endpoint)

let session = LanguageModelSession(model: model)
for try await snapshot in session.streamResponse(to: Prompt("Write a haiku about Swift.")) {
  print(snapshot.content)
}
```

## Topics

### Guides

- <doc:ChoosingAProtocol>
- <doc:StructuredOutputAndTools>
- <doc:ImageAndFileAttachments>
- <doc:AuthenticationAndTransport>
- <doc:ErrorHandlingAndRetries>

### 简体中文

- <doc:ChineseGuide>

### Endpoints and Model Discovery

- ``RemoteEndpoint``
- ``OpenAIEndpoint``
- ``GeminiEndpoint``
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

### Shared Inference Policies

- ``ExecutionPolicy``
- ``AttachmentPolicy``
- ``ReasoningReplayScope``

### OpenAI Options

- ``OpenAIChatCompletionsModel/Options``
- ``OpenAIResponsesModel/Options``
- ``OpenAIStructuredOutput``
- ``OpenAIJSONSchemaOptions``
- ``OpenAIConstraintEncoding``
- ``OpenAIToolOptions``
- ``OpenAIChatCompletionsModel/Compatibility``
- ``OpenAIChatCompletionsModel/ReasoningReplay``
- ``OpenAIChatCompletionsModel/ReasoningDialect``

### Gemini Options

- ``GeminiInteractionsModel/Options``
- ``GeminiInteractionsModel/ThinkingSummaries``
- ``GeminiInteractionsModel/ImageResolution``
- ``GeminiInteractionsModel/CacheWrites``
- ``GeminiInteractionsModel/FunctionCallArguments``

### Image and File Attachments

- ``ImageEncoding``
- ``ImageEncoding/Format``
- ``ImageEncodingError``
- ``PromptFile``
- ``FileAttachmentOptions``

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
