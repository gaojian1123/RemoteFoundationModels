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

let model = OpenAIResponsesModel(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey)
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Explain Swift structured concurrency."))
```

Use ``GeminiInteractionsModel`` with Google's native Interactions endpoint:

```swift
import FoundationModels
import RemoteFoundationModels

let model = GeminiInteractionsModel(
  baseURL: GeminiInteractionsModel.defaultBaseURL,
  modelID: "gemini-2.5-flash",
  authentication: .apiKey(geminiKey)
)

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

### Language Models and Executors

- ``OpenAIChatCompletionsModel``
- ``OpenAIChatCompletionsModel/Executor``
- ``OpenAIResponsesModel``
- ``OpenAIResponsesModel/Executor``
- ``GeminiInteractionsModel``
- ``GeminiInteractionsModel/Executor``

### OpenAI Options

- ``OpenAIChatCompletionsOptions``
- ``OpenAIResponsesOptions``
- ``OpenAISchemaEncoding``
- ``OpenAIChatReasoningDialect``

### Gemini Options

- ``GeminiInteractionsOptions``
- ``GeminiSchemaEncoding``
- ``GeminiAPIVersion``
- ``GeminiThinkingSummaries``
- ``GeminiThinkingLevel``
- ``GeminiImageResolution``

### Authentication, Storage, and Retry Policies

- ``RemoteAuthentication``
- ``ServerStoragePolicy``
- ``ImplicitCacheControl``
- ``RetryPolicy``

### Model Discovery

- ``ModelDiscoveryClient``
- ``DiscoveredModel``
- ``ModelDiscoveryProtocol``
- ``ModelDiscoveryAuthStyle``
- ``ModelDiscoveryPage``
- ``ModelDiscoveryCustomEndpoint``

### Image and PDF Attachments

- ``ImageEncoding``
- ``ImageEncoding/Mode``
- ``ImageEncoding/Normalization``
- ``ImageEncoding/Format``
- ``ImageEncoding/BackgroundColor``
- ``ImageEncoding/MetadataPolicy``
- ``ImageEncoding/PassthroughFormat``
- ``EncodedImage``
- ``ImageEncodingError``
- ``PDFAttachmentOptions``

### HTTP Transport and Observation

- ``HTTPTransport``
- ``URLSessionHTTPTransport``
- ``URLSessionHTTPTransport/Configuration``
- ``URLSessionHTTPTransport/RedirectPolicy``
- ``URLSessionHTTPTransport/RedirectContext``
- ``URLSessionHTTPTransport/RedirectDecision``
- ``HTTPRequest``
- ``HTTPResponse``
- ``HTTPStreamResponse``
- ``HTTPHeaders``
- ``OutboundRequestSnapshot``
- ``OutboundRequestObserver``
- ``RemoteTokenUsage``
- ``TokenUsageObserver``

### Errors and JSON Values

- ``RemoteModelError``
- ``JSONValue``
- ``JSONObject``
- ``JSONParsingError``
