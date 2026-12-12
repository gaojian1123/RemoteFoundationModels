# ``RemoteFoundationModels``

Zero-dependency Apple `FoundationModels` adapters for remote OpenAI and Google Gemini inference protocols, stateless model discovery, and cross-platform image attachment encoding.

## Overview

`RemoteFoundationModels` bridges Apple's OS 27 `FoundationModels` (`LanguageModel` and `LanguageModelExecutor`) to remote inference servers across iOS, macOS, visionOS, and watchOS without importing `UIKit` or `AppKit`.

Three protocol adapters conform directly to `LanguageModel` and plug into `LanguageModelSession` for text streaming, tool calling, `@Generable` structured output, reasoning, and native image attachments:

- ``OpenAIChatCompletionsModel`` for OpenAI Chat Completions and OpenAI-compatible gateways.
- ``OpenAIResponsesModel`` for the OpenAI Responses API with stateless encrypted reasoning continuity.
- ``GeminiInteractionsModel`` for the native Google Gemini Interactions `steps` SSE protocol.

### Privacy and Stateless Defaults

- Every executor configuration is a keyless `Hashable & Sendable` value with zero secrets or closures; credentials live on the model via ``RemoteAuthentication``.
- ``ServerStoragePolicy/notStored`` (`"store": false`) is enabled by default on OpenAI Responses and Gemini Interactions.
- ``URLSessionHTTPTransport`` uses ephemeral `URLSession` pools (`urlCache = nil`, no cookie/credential persistence), preserves auth headers across same-origin redirects, and refuses cross-origin redirects with ``RemoteModelError/redirectRefused(originalURL:redirectedURL:statusCode:)``.
- ``OutboundRequestObserver`` strips all authentication headers before delivering ``OutboundRequestSnapshot`` values.
- ``ImageEncoding`` strips EXIF/GPS/TIFF metadata and normalizes orientation to opaque sRGB JPEG using `CoreGraphics` and `ImageIO`.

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
- ``EncodedImage``
- ``ImageEncodingError``

### HTTP Transport and Observation

- ``HTTPTransport``
- ``URLSessionHTTPTransport``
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
