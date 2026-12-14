# ``RemoteFoundationModels``

Apple `FoundationModels` adapters for remote OpenAI and Google Gemini inference protocols, model discovery, and cross-platform image attachment encoding.

## Overview

`RemoteFoundationModels` bridges Apple's OS 27 `FoundationModels` (`LanguageModel` and `LanguageModelExecutor`) to remote inference servers across iOS, macOS, visionOS, and watchOS without importing `UIKit` or `AppKit`.

Three protocol adapters conform directly to `LanguageModel` and plug into `LanguageModelSession` for text streaming, tool calling, `@Generable` structured output, reasoning, and native image attachments:

- ``OpenAIChatCompletionsModel`` for OpenAI Chat Completions and OpenAI-compatible gateways.
- ``OpenAIResponsesModel`` for the OpenAI Responses API with stateless encrypted reasoning continuity.
- ``GeminiInteractionsModel`` for the native Google Gemini Interactions `steps` SSE protocol.

### Quick Start

```swift
import Foundation
import FoundationModels
import RemoteFoundationModels

let model = OpenAIResponsesModel(
  baseURL: URL(string: "https://api.openai.com/v1")!,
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
  modelID: "gemini-2.5-flash",
  authentication: .apiKey(geminiKey)
)

let session = LanguageModelSession(model: model)
for try await snapshot in session.streamResponse(to: Prompt("Write a haiku about Swift.")) {
  print(snapshot.content)
}
```

Discover available models from OpenAI-compatible or Gemini native endpoints with ``ModelDiscoveryClient``:

```swift
let client = ModelDiscoveryClient()
let models = try await client.listModels(
  baseURL: GeminiInteractionsModel.defaultBaseURL,
  protocol: .geminiNative(apiVersion: "v1beta"),
  authentication: .apiKey(geminiKey)
)
```

## Topics

### Language Models and Executors

- ``OpenAIChatCompletionsModel``
- ``OpenAIResponsesModel``
- ``GeminiInteractionsModel``
- ``GeminiInteractionsExecutor``

### OpenAI Options and Compatibility

- ``OpenAIChatCompletionsOptions``
- ``OpenAIResponsesOptions``
- ``OpenAIChatReasoningDialect``
- ``CompatibilityPolicy``
- ``OpenAICompatibilityCapabilities``
- ``CompatibilityEvent``
- ``CompatibilityEventObserver``

### Gemini Options

- ``GeminiInteractionsOptions``
- ``GeminiInteractionsAPIVersion``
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

### Image Attachments

- ``ImageEncoding``
- ``ImageEncoding/Mode``
- ``ImageEncoding/Normalization``
- ``ImageEncoding/Format``
- ``ImageEncoding/BackgroundColor``
- ``ImageEncoding/MetadataPolicy``
- ``ImageEncoding/PassthroughFormat``
- ``EncodedImage``
- ``ImageEncodingError``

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
