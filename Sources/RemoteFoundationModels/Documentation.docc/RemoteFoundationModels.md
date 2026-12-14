# ``RemoteFoundationModels``

Apple `FoundationModels` adapters for OpenAI, Gemini, and Anthropic inference, model discovery, and image and PDF inputs.

## Overview

`RemoteFoundationModels` bridges Apple's OS 27 `FoundationModels` (`LanguageModel` and `LanguageModelExecutor`) to remote inference servers across iOS, macOS, visionOS, and watchOS without importing `UIKit` or `AppKit`.

Four protocol adapters conform directly to `LanguageModel` and plug into `LanguageModelSession` for text streaming, tool calling, `@Generable` structured output, reasoning, and native image attachments:

- ``OpenAIChatCompletionsModel`` for OpenAI Chat Completions and OpenAI-compatible gateways.
- ``OpenAIResponsesModel`` for the OpenAI Responses API with stateless encrypted reasoning continuity.
- ``GeminiInteractionsModel`` for the native Google Gemini Interactions `steps` SSE protocol.
- ``AnthropicMessagesModel`` for the Anthropic Messages API and compatible gateways.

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

### Messages and model discovery

The Messages adapter uses `anthropic-version: 2026-10-21`. For an older gateway, select `.v20230601` in both the model options and the discovery protocol. Per-request output limits override `defaultMaxTokens` (4096). No cache breakpoint or thinking override is sent by default.

```swift
let model = AnthropicMessagesModel(
  modelID: "claude-sonnet-4-6",
  authentication: .apiKey(anthropicKey),
  options: .init(
    thinking: .adaptive(display: .summarized),
    promptCaching: .systemPrefix(ttl: .oneHour)
  )
)
let session = LanguageModelSession(model: model, instructions: "Be concise.")
let reply = try await session.respond(
  to: "Explain Swift actors.",
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

Use `.automatic()` to move the cache breakpoint as history grows, or `.systemPrefix()` to cache through system instructions only. Both default to a five-minute TTL. Cache writes may incur charges.

Reasoning level controls `output_config.effort` independently of `thinking` and structured `format`. Signed and redacted thinking blocks replay only for a matching endpoint, protocol and model. Messages rejects empty or whitespace-only prompts without attachments before dispatch.

Client tools request `strict: true`; `.adaptive` can omit that field after an explicit rejection. The executor checks the entire batch for enabled tool names and JSON object arguments, leaving semantic errors to the tool. Optional fields remain optional in both the initial and portable schemas.

With tools enabled, guided generation buffers text until the stop reason distinguishes a tool call from the final answer. Only the final answer is validated against the original schema after reporting usage. Refusal and context overflow throw `LanguageModelError`; `pause_turn` is unsupported and returns ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)``.

Discover available models with ``ModelDiscoveryClient``:

```swift
let client = ModelDiscoveryClient()
let models = try await client.listModels(
  baseURL: GeminiInteractionsModel.defaultBaseURL,
  protocol: .geminiNative(apiVersion: "v1beta"),
  authentication: .apiKey(geminiKey)
)
let claudeModels = try await client.listModels(
  baseURL: AnthropicMessagesModel.defaultBaseURL,
  protocol: .anthropic,
  authentication: .apiKey(anthropicKey)
)
```

Messages discovery uses `/v1/models?limit=1000` with `after_id` pagination. It uses the reported `lifecycle`, not the retirement date, to identify retired models. Client tool support remains unknown when only server tool metadata is available.

### Inline PDF input

On OS 27.2+ with Xcode 27.2+, set `pdfAttachments: .init()` on any adapter's options to enable PDF input for a vision model. Pass a `DataAttachmentRepresentable` wrapping `Transcript.DataAttachment(contentType: .pdf, content: pdfBytes)` in a user prompt. Check `supportsDataAttachmentType(.pdf)` before building the prompt. The endpoint must also accept PDFs.

``PDFAttachmentOptions`` limits all retained PDF bytes per request to 10 MiB by default, before Base64 encoding. Invalid headers, disabled inputs, unsupported positions or excessive sizes throw `LanguageModelError.unsupportedTranscriptContent` before dispatch. PDFs bypass image processing and retain their original metadata. ``OutboundRequestSnapshot/hasPDFAttachments`` is independent of the image flag. Authentication headers are removed from snapshots, but the URL and body, including documents, are not redacted.

### Proxies and Responses gateways

Keep long-lived credentials on a backend. Use `RemoteAuthentication.apiKeyProvider` for short-lived credentials in the native header, or supply your own proxy headers:

```swift
let model = AnthropicMessagesModel(
  modelID: "claude-sonnet-4-6",
  baseURL: URL(string: "https://proxy.example.com/anthropic")!,
  authentication: .headersProvider {
    let token = try await tokenProvider.validAccessToken()
    return ["Authorization": "Bearer \(token)"]
  }
)
```

For ``OpenAIResponsesModel``, use `https://openrouter.ai/api/v1` with a gateway key, or a local URL such as `http://localhost:11434/v1` (Ollama) or `http://localhost:8000/v1` (vLLM). Use `.none` only for unauthenticated servers. `OpenAIResponsesOptions(compatibilityPolicy: .adaptive)` keeps `store: false` while adapting to rejected optional fields. Offline tests cover these request shapes, not live endpoint availability. The opt-in `ResponsesGatewayLiveSmokeTests` and `AnthropicLiveSmokeTests` suites require `RFM_LIVE_TESTS=1` and their respective environment settings described in the README.

## Topics

### Language Models and Executors

- ``OpenAIChatCompletionsModel``
- ``OpenAIResponsesModel``
- ``GeminiInteractionsModel``
- ``GeminiInteractionsExecutor``
- ``AnthropicMessagesModel``
- ``AnthropicMessagesModel/Executor``

### Anthropic Options

- ``AnthropicMessagesOptions``
- ``AnthropicAPIVersion``
- ``AnthropicMessagesOptions/Thinking``
- ``AnthropicMessagesOptions/PromptCaching``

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

### Image and PDF Attachments

- ``PDFAttachmentOptions``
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
