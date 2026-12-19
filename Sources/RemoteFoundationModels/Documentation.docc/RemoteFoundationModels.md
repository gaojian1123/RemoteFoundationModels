# ``RemoteFoundationModels``

Apple `FoundationModels` adapters for remote OpenAI and Google Gemini inference protocols, model discovery, and cross-platform image and opt-in PDF attachment encoding.

## Overview

`RemoteFoundationModels` bridges Apple's OS 27 `FoundationModels` (`LanguageModel` and `LanguageModelExecutor`) to remote inference servers across iOS, macOS, visionOS, and watchOS without importing `UIKit` or `AppKit`.

Three protocol adapters conform directly to `LanguageModel` and plug into `LanguageModelSession` for text streaming, tool calling, `@Generable` structured output, reasoning, native image attachments, and opt-in OS 27.2+ inline PDF prompt attachments:

- ``OpenAIChatCompletionsModel`` for OpenAI Chat Completions and OpenAI-compatible gateways.
- ``OpenAIResponsesModel`` for the OpenAI Responses API with stateless encrypted reasoning continuity.
- ``GeminiInteractionsModel`` for the native Google Gemini Interactions `steps` SSE protocol.

### Quick Start

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(apiKey))
let model = OpenAIResponsesModel(id: "gpt-5", endpoint: endpoint)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Explain Swift structured concurrency."))
```

Use ``GeminiInteractionsModel`` with Google's native Interactions endpoint:

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.geminiBaseURL, authentication: .apiKey(geminiKey))
let model = GeminiInteractionsModel(id: "gemini-2.5-flash", endpoint: endpoint)

let session = LanguageModelSession(model: model)
for try await snapshot in session.streamResponse(to: Prompt("Write a haiku about Swift.")) {
  print(snapshot.content)
}
```

Explore the topic guides below for protocol and gateway configuration (<doc:ChoosingAProtocol>),
structured output and tool calling (<doc:StructuredOutputAndTools>), image and opt-in PDF
attachments (<doc:ImageAndPDFAttachments>), authentication and custom transport
(<doc:AuthenticationAndTransport>), and error handling and retries (<doc:ErrorHandlingAndRetries>).

## Topics

### Guides

- <doc:ChoosingAProtocol>
- <doc:StructuredOutputAndTools>
- <doc:ImageAndPDFAttachments>
- <doc:AuthenticationAndTransport>
- <doc:ErrorHandlingAndRetries>

### Endpoints and Model Discovery

- ``RemoteEndpoint``
- ``RemoteAuthentication``
- ``DiscoveredModel``
- ``ModelDiscoveryProtocol``

### Language Models and Executors

- ``OpenAIChatCompletionsModel``
- ``OpenAIChatCompletionsModel/Executor``
- ``OpenAIResponsesModel``
- ``OpenAIResponsesModel/Executor``
- ``GeminiInteractionsModel``
- ``GeminiInteractionsModel/Executor``

### OpenAI Options

- ``OpenAIChatCompletionsModel/Options``
- ``OpenAIResponsesModel/Options``
- ``OpenAISchemaEncoding``
- ``OpenAIChatCompletionsModel/ReasoningDialect``

### Gemini Options

- ``GeminiInteractionsModel/Options``
- ``GeminiInteractionsModel/SchemaEncoding``
- ``GeminiAPIVersion``
- ``GeminiInteractionsModel/ThinkingSummaries``
- ``GeminiInteractionsModel/ImageResolution``
- ``GeminiInteractionsModel/ImplicitCacheControl``

### Image and PDF Attachments

- ``ImageEncoding``
- ``ImageEncoding/Format``
- ``ImageEncodingError``
- ``PDFAttachmentOptions``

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
