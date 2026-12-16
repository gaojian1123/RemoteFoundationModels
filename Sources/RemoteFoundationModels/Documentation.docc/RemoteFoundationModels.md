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

### Opt-In Inline PDF Attachments (OS 27.2+)

Inline PDF prompt attachments (`UTType.pdf` via `Transcript.DataAttachment`) are disabled by default (`pdfAttachments == nil`). Opt in by setting `pdfAttachments` to a ``PDFAttachmentOptions`` value with a positive `maxTotalBytes` (default `10 MiB`) on a model whose `capabilities` include `.vision`:

```swift
let model = OpenAIResponsesModel(
  baseURL: URL(string: "https://api.openai.com/v1")!,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey),
  options: OpenAIResponsesOptions(pdfAttachments: .default)
)
```

PDFs are accepted only in user `.prompt` entries, validated for non-empty content, the 5-byte `%PDF-` header, and aggregate raw byte size before Base64 encoding, and flagged via ``OutboundRequestSnapshot/hasPDFAttachments`` independently of ``OutboundRequestSnapshot/hasImageAttachments``. Original PDF document metadata is not stripped, and PDFs retained in stateless session transcripts are replayed inline on later turns within that session.

### Stateless Responses Gateways (OpenRouter, Ollama, vLLM)

``OpenAIResponsesModel`` can target Responses-capable gateways with ``ServerStoragePolicy/notStored`` (`store: false`) and explicit static options such as `includesEncryptedReasoning`, `replaysItemIDs`, `usesStrictToolSchemas`, and `schemaEncoding`:

```swift
let openRouter = OpenAIResponsesModel(
  baseURL: URL(string: "https://openrouter.ai/api/v1")!,
  modelID: "openai/gpt-5-mini",
  authentication: .apiKey(openRouterKey),
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)

let ollama = OpenAIResponsesModel(
  baseURL: URL(string: "http://localhost:11434/v1")!,
  modelID: "qwen3:8b",
  authentication: .none,
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false,
    usesStrictToolSchemas: false
  )
)

let vllm = OpenAIResponsesModel(
  baseURL: URL(string: "http://localhost:8000/v1")!,
  modelID: "Qwen/Qwen3-8B",
  authentication: .none,
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)
```

Offline tests verify endpoint resolution, stateless `store: false` requests, explicit static wire options, and tool `call_id` round-trips, but do not certify live third-party gateways or full Open Responses conformance. Run the gated `ResponsesGatewayLiveSmokeTests` suite (`RFM_LIVE_TESTS=1`, `RFM_LIVE_RESPONSES_BASE_URL`, `RFM_LIVE_RESPONSES_MODEL`, optional `RFM_LIVE_RESPONSES_API_KEY`) to validate a live server.

### Short-Lived Backend Proxy Authentication

For distributed and mobile apps, keep long-lived upstream API keys on your backend rather than inside the app binary. Point `baseURL` at your backend proxy and provide short-lived tokens per request with ``RemoteAuthentication/apiKeyProvider(_:)`` (standard `Authorization: Bearer` / `x-goog-api-key` headers) or ``RemoteAuthentication/headersProvider(_:)`` (custom proxy headers such as `X-Gateway-Token` and `X-Tenant-ID`). Supply custom credentials through ``RemoteAuthentication`` rather than `extraHeaders`: ``OutboundRequestObserver`` strips standard sensitive headers and headers provided via ``RemoteAuthentication`` from ``OutboundRequestSnapshot/headers``, but does not strip non-standard headers in `extraHeaders` or redact ``OutboundRequestSnapshot/url`` or ``OutboundRequestSnapshot/bodyData``.

## Topics

### Language Models and Executors

- ``OpenAIChatCompletionsModel``
- ``OpenAIResponsesModel``
- ``GeminiInteractionsModel``
- ``GeminiInteractionsExecutor``

### OpenAI Options

- ``OpenAIChatCompletionsOptions``
- ``OpenAIResponsesOptions``
- ``OpenAISchemaEncoding``
- ``OpenAIChatReasoningDialect``

### Gemini Options

- ``GeminiInteractionsOptions``
- ``GeminiSchemaEncoding``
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
