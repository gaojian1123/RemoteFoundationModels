# RemoteFoundationModels

[![CI](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml/badge.svg)](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![DocC Documentation](https://img.shields.io/badge/DocC-Documentation-blue)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
[![Latest Release](https://img.shields.io/github/v/release/gaojian1123/RemoteFoundationModels)](https://github.com/gaojian1123/RemoteFoundationModels/releases)
[![License](https://img.shields.io/github/license/gaojian1123/RemoteFoundationModels)](LICENSE)

English | [简体中文](README.zh-CN.md)

Drop-in Apple OS 27 `FoundationModels` (`LanguageModel` & `LanguageModelExecutor`) adapters for remote OpenAI, Google Gemini, and OpenAI-compatible inference servers.

Plug any supported remote model straight into `LanguageModelSession` using the same `Prompt`, `@Generable`, `Tool`, streaming, reasoning, and native image (plus opt-in OS 27.2+ inline PDF) attachment APIs as on-device Apple Intelligence—with zero external package dependencies and zero `UIKit` / `AppKit` imports.

## Highlights

- **Native `FoundationModels` ergonomics**: Single-module `import RemoteFoundationModels` exposes all adapters, model discovery, image encoding, and transport types under Swift 6 strict concurrency.
- **Cross-platform Apple OS 27.0+**: Runs identically across iOS, macOS, visionOS, and watchOS using `CoreGraphics` and `ImageIO` (no `UIKit` / `AppKit`).
- **Privacy-first transport**: Built-in transports use ephemeral sessions without cookies or disk cache and refuse cross-origin redirects. Images are stripped of EXIF/GPS metadata. Responses and Gemini Interactions always request `store: false`.
- **Deterministic structured output & tool calling**: Explicit `schemaEncoding` (`OpenAISchemaEncoding`: `.strict`, `.portable`, `.jsonObject`; `GeminiInteractionsModel.SchemaEncoding`: `.strict`, `.portable`) with full client-side `@Guide` validation for both structured outputs and tool call arguments, automatic tool call/output pairing, and streaming reasoning replay.
- **Reusable endpoints**: Share one `RemoteEndpoint` between model discovery and inference, including authentication, extra headers, and transport.

## Choosing a Protocol

| Model | Endpoint | Default Auth Header | Best For |
| --- | --- | --- | --- |
| `OpenAIResponsesModel` | `POST .../responses` | `Authorization: Bearer` | Modern OpenAI models (`gpt-5`, reasoning models) and Responses-capable gateways |
| `OpenAIChatCompletionsModel` | `POST .../chat/completions` | `Authorization: Bearer` | OpenAI-compatible gateways & local servers (OpenRouter, Azure, Ollama, vLLM, LM Studio) |
| `GeminiInteractionsModel` | `POST .../{version}/interactions` | `x-goog-api-key` | Google Gemini models via the native Interactions API |

## Requirements

- Swift 6.4+
- Xcode 27.2+
- iOS 27.0+ · macOS 27.0+ · visionOS 27.0+ · watchOS 27.0+

## Installation

### Swift Package Manager (`Package.swift`)

Replace `<latest-release>` with the latest tag from [Releases](https://github.com/gaojian1123/RemoteFoundationModels/releases) (or the badge above):

```swift
dependencies: [
  .package(
    url: "https://github.com/gaojian1123/RemoteFoundationModels.git",
    .upToNextMinor(from: "<latest-release>")
  ),
],
targets: [
  .target(
    name: "MyApp",
    dependencies: [
      .product(name: "RemoteFoundationModels", package: "RemoteFoundationModels"),
    ]
  ),
]
```

> [!NOTE]
> `RemoteFoundationModels` is currently pre-`1.0` (`0.x`). Minor releases (`0.x.0`) may include breaking API changes while patch releases (`0.x.y`) remain source-compatible. Pinning with `.upToNextMinor(from: "<latest-release>")` avoids unintended minor upgrades; use `from: "<latest-release>"` if you want SwiftPM to resolve across `0.x` minors up to `< 1.0.0`.

### Xcode

Open **File → Add Package Dependencies...** and enter:

```text
https://github.com/gaojian1123/RemoteFoundationModels.git
```

## Quick Start

Every adapter conforms to `FoundationModels.LanguageModel` and works directly with `LanguageModelSession`. Create an endpoint with an explicit address and credentials, then choose a model by its ID. Discovery is optional.

### OpenAI Responses (`OpenAIResponsesModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(apiKey))
let model = OpenAIResponsesModel(id: "gpt-5", endpoint: endpoint)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

### OpenAI Chat Completions (`OpenAIChatCompletionsModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(apiKey))
let model = OpenAIChatCompletionsModel(id: "gpt-4.1", endpoint: endpoint)

let session = LanguageModelSession(model: model)
for try await snapshot in session.streamResponse(to: Prompt("Write a haiku about Swift.")) {
  print(snapshot.content)
}
```

### Google Gemini Interactions (`GeminiInteractionsModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.geminiBaseURL, authentication: .apiKey(geminiKey))
let model = GeminiInteractionsModel(id: "gemini-2.5-flash", endpoint: endpoint)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(
  to: Prompt("Explain structured concurrency in one paragraph."),
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

<details>
<summary>Protocol-specific wire behavior & advanced options</summary>

- **OpenAI Responses (`OpenAIResponsesModel.Options`)**:
  - Requests `include: ["reasoning.encrypted_content"]` by default for reasoning continuity across turns.
  - Suppresses intermediate `commentary` phase messages during `@Generable` guided generation.
- **OpenAI Chat Completions (`OpenAIChatCompletionsModel.Options`)**:
  - Collision-safe parallel tool call assembly even when gateways reuse `index: 0`.
  - Extracts streaming `<think>...</think>` / `<thinking>...</thinking>` blocks (`extractsTaggedReasoning`) only when structured reasoning fields are absent, and replays same-origin reasoning across multi-dialect endpoints (`reasoningDialect: OpenAIChatCompletionsModel.ReasoningDialect` supporting `reasoning_content`, `reasoning`, `reasoning_details`, and Google `thought_signature`).
- **Google Gemini Interactions (`GeminiInteractionsModel.Options`)**:
  - Smart URL normalization recognizes existing `v1` / `v1beta` / `v1alpha` / `/interactions` / `/openai` path suffixes without duplicating version segments.
  - Uses the native `steps` SSE protocol (`interaction.created`, `step.start`, `step.delta`, `step.stop`, `interaction.completed`, `requires_action`, `requires_continuation` bounded by `maxContinuations`, default `4`).
  - Preserves pure-signature `thought` steps (even with empty `summary`) in `Transcript.Entry.reasoning` and replays current-turn thoughts + signatures verbatim across tool rounds while pruning prior-turn reasoning by default (`replaysPriorTurnReasoning = false`).
  - Omits deprecated sampling parameters (`temperature`, `top_p`, `top_k`) by default unless `sendsDeprecatedSamplingParameters: true` is opted into for legacy Gemini 2.5 models.
  - Maps Gemini's separate thought counter to Apple's inclusive output convention (`output.totalTokenCount = total_output_tokens + total_thought_tokens`, `output.reasoningTokenCount = total_thought_tokens`). Pure tool turns (`requires_action`) attach usage to `.toolCalls` (falling back to `.reasoning`).
  - Serializes both structured output (`response_format: { "type": "text", "mime_type": "application/json", "schema": ... }`) and tool parameter schemas (`tools[].parameters`) using the configured `schemaEncoding` (`GeminiInteractionsModel.SchemaEncoding`: `.strict` by default, or `.portable`).

</details>

## Usage Guides

### Structured Output (`@Generable` & `@Guide`)

Use standard `FoundationModels` `@Generable` types and `@Guide` constraints with either `respond(to:generating:)` or `streamResponse(to:generating:)`:

```swift
@Generable
struct ReceiptSummary {
  @Guide(description: "Merchant name")
  var merchant: String

  @Guide(description: "Confidence score from 1 to 10", .range(1...10))
  var confidence: Int
}

let response = try await session.respond(
  to: Prompt("Extract the merchant from: Blue Bottle Coffee, $6.50."),
  generating: ReceiptSummary.self
)
print(response.content.merchant, response.content.confidence)
```

Configure wire **Schema Encoding** explicitly via `schemaEncoding` on model options (`OpenAISchemaEncoding` on `OpenAIResponsesModel.Options` / `OpenAIChatCompletionsModel.Options`, and `GeminiInteractionsModel.SchemaEncoding` on `GeminiInteractionsModel.Options`), applied consistently to both structured output and tool parameter schemas without runtime HTTP 400 guessing:
- **`.strict` (default)**: Sends the full normalized JSON Schema (`json_schema` with `strict: true` for OpenAI structured outputs; function tool `"strict"` flags are controlled separately via `usesStrictToolSchemas`).
- **`.portable`**: Sends a 13-keyword universal JSON Schema subset with unsupported `@Guide` constraints folded into `description` prose (still using `json_schema` with `strict: true` for OpenAI structured outputs).
- **`.jsonObject` (`OpenAISchemaEncoding` only)**: Uses `json_object` wire format with prompt-guided schema instructions and Markdown code fence stripping for structured outputs, and the 13-keyword portable schema for tool parameters.

Every `schemaEncoding` mode runs full **client-side `@Guide` validation** against the original schema, throwing `GeneratedContent.ParsingError` on constraint violations or truncated JSON.

### Tool Calling (`Tool`)

Register any `FoundationModels.Tool` on `LanguageModelSession`:

```swift
struct WeatherTool: Tool {
  let name = "get_weather"
  let description = "Return the current weather for a city."

  @Generable
  struct Arguments {
    @Guide(description: "City name")
    var city: String
  }

  func call(arguments: Arguments) async throws -> String {
    "Sunny, 22°C in \(arguments.city)"
  }
}

let session = LanguageModelSession(model: model, tools: [WeatherTool()])
let response = try await session.respond(to: "What's the weather in Tokyo?")
```

Before invoking `Tool.call(arguments:)`, all three adapters wait for a successful tool round, check that the tool is enabled for the current turn, and validate its assembled arguments against the original `@Guide` schema. Complete arguments or a Gemini `step.stop` event alone cannot trigger a tool. Disabled tools and constraint violations throw `GeneratedContent.ParsingError`; malformed OpenAI tool JSON throws `RemoteModelError.incompatibleEndpoint`.

Each result pairs with one earlier call by tool name and ID. Unmatched calls and results are removed before encoding. Current-turn reasoning is preserved across multi-round tool loops while prior-turn reasoning is pruned by default (`replaysPriorTurnReasoning = false`).

### Native Image & Opt-In PDF Attachments

Pass images using standard `FoundationModels` `Attachment(cgImage)` / `Attachment(imageURL:)` segments (or, on OS 27.2+, `DataAttachmentRepresentable` / `Transcript.DataAttachment`, with `supportsDataAttachmentType(_:)` implemented on all three models):

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

`ImageEncoding` uses `CoreGraphics` and `ImageIO` (zero `UIKit` / `AppKit`) backed by a memory-pressure-aware LRU cache. It always normalizes images by downscaling to `maxLongEdge` (default `2048`, or `nil` for native resolution), baking EXIF orientation upright, stripping 100% of EXIF, GPS, TIFF, and IPTC metadata, and disabling embedded thumbnails. By default (`ImageEncoding.default`), it flattens alpha onto opaque sRGB white and encodes sRGB JPEG at `quality: 0.85`. Configure `imageEncoding` on model options to adjust JPEG quality (`ImageEncoding(format: .jpeg(quality: ...), maxLongEdge: ...)`), opt into lossless alpha-preserving PNG (`ImageEncoding.losslessPNG` or `format: .png`), or disable downscaling (`maxLongEdge: nil`). OpenAI adapters serialize `data:<mimeType>;base64,...` URIs; `GeminiInteractionsModel` serializes native inline image blocks with raw Base64, `mime_type`, and optional `GeminiInteractionsModel.ImageResolution`.

#### Opt-In Inline PDF Attachments (OS 27.2+)

Inline PDF prompt attachments (`UTType.pdf` via `Transcript.DataAttachment` / `DataAttachmentRepresentable`) are **disabled by default** (`pdfAttachments == nil`) across `OpenAIResponsesModel`, `OpenAIChatCompletionsModel`, and `GeminiInteractionsModel`. Opt in by configuring `pdfAttachments` with `PDFAttachmentOptions` on a model whose `capabilities` include `.vision`:

```swift
let pdfModel = OpenAIResponsesModel(
  id: "gpt-5",
  endpoint: .init(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(apiKey)),
  options: .init(
    pdfAttachments: .default // 10 MiB aggregate raw byte limit
  )
)
```

Key validation and privacy characteristics:
- **Validation before dispatch**: Accepted only in user `.prompt` entries (rejected in system instructions and paired `.toolOutput` entries). Each PDF must be non-empty and begin with the 5-byte `%PDF-` header, and the aggregate raw size of all retained PDFs in the request must not exceed `maxTotalBytes` (default `10 * 1024 * 1024`, checked before Base64 encoding; exact limit allowed). Violations throw `LanguageModelError.unsupportedTranscriptContent` before any HTTP request is sent.
- **Inline Base64 wire encoding**: Serialized inline as `input_file` (`OpenAIResponsesModel`), `file` (`OpenAIChatCompletionsModel`), or `document` with raw Base64 (`GeminiInteractionsModel`)—no Files API uploads or remote PDF URLs.
- **Privacy caveats**: Unlike `ImageEncoding`, original PDF bytes are sent verbatim without stripping PDF document metadata or embedded objects. PDFs kept in a `LanguageModelSession`'s transcript history are replayed inline on subsequent turns within that session and continue counting toward `maxTotalBytes`.

### Third-Party & Local OpenAI-Compatible Endpoints

Adapters default strictly to the official OpenAI protocol specifications without automatic runtime parameter stripping or error-message probing. When targeting local servers or OpenAI-compatible gateways that differ on specific wire parameters, configure those differences explicitly via static options:

```swift
// Local unauthenticated Chat Completions server (Ollama, LM Studio, vLLM)
let localModel = OpenAIChatCompletionsModel(
  id: "qwen3:8b",
  endpoint: .init(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none),
  options: .init(
    schemaEncoding: .portable,
    usesStrictToolSchemas: false,
    usesLegacyMaxTokens: true,
    includesStreamUsage: false
  )
)
```

#### Stateless Responses Gateways (OpenRouter, Ollama, vLLM)

`OpenAIResponsesModel` always sends `store: false` and never emits `previous_response_id` or `conversation`. When targeting Responses-capable third-party or local gateways, override static wire options such as `includesEncryptedReasoning`, `replaysItemIDs`, `usesStrictToolSchemas`, or `schemaEncoding` as needed:

```swift
// Local or third-party Responses gateway (Ollama, vLLM, OpenRouter — use .apiKey(...) if authenticated)
let gatewayResponses = OpenAIResponsesModel(
  id: "qwen3:8b",
  endpoint: .init(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none),
  options: .init(
    includesEncryptedReasoning: false,
    replaysItemIDs: false,
    usesStrictToolSchemas: false
  )
)
```

Live gateway conformance varies by server and is not certified by the offline test suite; verify against your target endpoint with the gated `ResponsesGatewayLiveSmokeTests` command below.

### Model Discovery

List an OpenAI-compatible or native Gemini catalog using the same endpoint as inference. Each lookup has its own request timeout, retry policy, and page limit (20 by default).

```swift
let openAI = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(openAIKey))
let openAIModels = try await openAI.listModels(for: .openAICompatible)

let gemini = RemoteEndpoint(baseURL: RemoteEndpoint.geminiBaseURL, authentication: .apiKey(geminiKey))
let geminiModels = try await gemini.listModels(for: .geminiNative(apiVersion: .v1beta), maxPages: 5)
```

Use `DiscoveredModel.id`, not the display name, to select a model. OpenAI-compatible IDs retain any `models/` prefix; only native Gemini resource names drop it. Results include optional display name, owner, context and output limits, and **tri-state `Bool?` capabilities** (`supportsVision`, `supportsToolCalling`, `supportsStructuredOutput`, `supportsReasoning`). Missing information stays `nil`. Discovery never changes the `capabilities` you declare on a model. Apps with their own catalog can supply identifiers directly.

## Authentication, Privacy & Observability

### Authentication (`RemoteAuthentication`) & Keyless Configurations

`RemoteEndpoint` holds credentials, nonsecret `extraHeaders`, and a transport. Each model's nested `Options` describes inference behavior, not a persisted settings format. Its `Executor.Configuration` is an opaque `Hashable & Sendable` value with **no credentials, request headers, or closures**. URL user information, query, and fragment stay out of executor identity. Direct executor calls reject a model from another HTTP origin before resolving credentials.

```swift
// Static API key (mapped automatically to `Authorization: Bearer` or `x-goog-api-key`)
RemoteAuthentication.apiKey("...")

// Resolve the key when preparing a turn or discovery lookup
RemoteAuthentication.apiKey {
  try await secretStore.loadAPIKey()
}

// Custom single header (static or async, e.g. Azure OpenAI `api-key`)
RemoteAuthentication.headers(["api-key": key])
RemoteAuthentication.headers { ["api-key": try await secretStore.loadAzureKey()] }

// Multi-header proxy gateway authentication (static or async)
RemoteAuthentication.headers(["X-Gateway-Token": token, "X-Tenant-ID": tenant])
RemoteAuthentication.headers {
  ["X-Gateway-Token": try await secretStore.loadToken(), "X-Tenant-ID": tenant]
}

// Local unauthenticated servers (Ollama, vLLM, LM Studio)
RemoteAuthentication.none
```

#### Short-Lived Backend Proxy Tokens for Distributed & Mobile Apps

For shipped iOS, macOS, visionOS, or watchOS apps, keep long-lived upstream provider API keys strictly on your backend rather than embedding them in client binaries. Point `baseURL` at your backend proxy and mint short-lived per-user tokens dynamically:
- Use `.apiKey(provider:)` (`.apiKey { ... }`) when your proxy accepts the protocol's standard credential header (`Authorization: Bearer` for OpenAI endpoints or `x-goog-api-key` for Gemini).
- Use `.headers(provider:)` (`.headers { ... }`) when your proxy expects custom headers (for example `X-Gateway-Token`, `X-Tenant-ID`, or a custom bearer scheme alongside correlation metadata).

> [!IMPORTANT]
> Use `RemoteAuthentication` for credentials and `extraHeaders` only for nonsecret metadata. A custom transport receives the **unredacted** URL, headers, prompts and attachments. Do not log raw requests.

### Token Usage and Custom Transport

Attach `tokenUsageObserver` to track usage for completed attempts, even when the output later fails client-side `@Guide` validation:

```swift
let dedicated = HTTPTransports.makeDedicated()
let endpoint = RemoteEndpoint(
  baseURL: proxyURL,
  authentication: .apiKey(token),
  extraHeaders: ["X-Tenant-ID": tenant],
  transport: dedicated.transport
)
let model = OpenAIResponsesModel(
  id: "gpt-5",
  endpoint: endpoint,
  tokenUsageObserver: { usage in
    print(
      "in=\(usage.inputTokens) out=\(usage.outputTokens)",
      "cached=\(usage.cachedInputTokens) reasoning=\(usage.reasoningTokens)"
    )
  }
)
// At sign-out, after using the endpoint:
dedicated.close()
```

Endpoints borrow `HTTPTransports.shared` by default. A dedicated transport has a separate `close` closure. Closing it cancels pending sends and active reads, including queued bytes and events, permanently rejects future sends with `CancellationError`, and does not affect other transports.

To customize networking, implement just `HTTPTransport.send(_:)`. For example, a wrapper can delegate to the shared transport without buffering streaming responses:

```swift
import Foundation
import RemoteFoundationModels

struct TracingTransport: HTTPTransport {
  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    var traced = request
    traced.headers["X-Request-ID"] = UUID().uuidString
    return try await HTTPTransports.shared.send(traced)
  }
}
```

`HTTPResponse` supplies asynchronous byte chunks and cancellation. The library collects discovery pages, parses inference streams, and reads at most 64 KiB of an HTTP error body. The SSE idle timeout (`sseIdleTimeout`, 60 seconds by default) resets only on actual events, not `: keep-alive` comments.

### Privacy & Security by Default

- **Built-in transports**: Ephemeral sessions disable caching, cookies, and credential storage. Same-origin redirects preserve authentication; cross-origin redirects fail with `RemoteModelError.redirectRefused`. Replacement network stacks must enforce their own redirect and privacy policies.
- **Metadata-free images (opt-in raw PDFs)**: `ImageEncoding` always strips 100% of EXIF, GPS, TIFF, and IPTC metadata and disables embedded thumbnails before upload; opt-in inline PDFs (`PDFAttachmentOptions`) are transmitted verbatim without stripping original PDF document metadata.
- **Stateless requests**: OpenAI Responses and Gemini Interactions send `"store": false`. This is separate from Gemini's implicit prefix caching.

To report a security issue privately, see [SECURITY.md](SECURITY.md).

## Error Handling & Retries

Inference adapters map failures to native `FoundationModels` errors or structured remote diagnostics. Model discovery throws `RemoteModelError`, underlying transport errors such as `URLError`, or `CancellationError`:

| Layer | Error Types | Notes |
| --- | --- | --- |
| **Apple `FoundationModels`** | `LanguageModelError.rateLimited`, `.timeout`, `.contextSizeExceeded`, `.guardrailViolation`, `.refusal`, `.unsupportedTranscriptContent`, `GeneratedContent.ParsingError`, `CancellationError` | Honors `Retry-After`, `retry-after-ms`, `google.rpc.RetryInfo`, and `x-should-retry`; `CancellationError` is strictly propagated and never retried. |
| **Structured `RemoteModelError`** | `missingCredentials`, `unauthorized`, `forbidden`, `quotaExceeded`, `incompatibleEndpoint`, `streamInterrupted`, `redirectRefused`, `authenticationChallengeCancelled`, `networkUnavailable`, `serverError`, `httpError` | Exposes `statusCode`, `providerCode`, `retryAfter`, `isRetryable`, and `isQuotaExhausted`. |

Key reliability guarantees:
- **Quota before throttling**: `RemoteModelError.quotaExceeded` (HTTP 402, `insufficient_quota`, `RESOURCE_EXHAUSTED`, spend limits) is **always classified before HTTP 429** so depleted accounts fail fast instead of retrying.
- **Pre-commit retries only**: `RetryPolicy` (default `maxRetries: 2` with exponential backoff, jitter, and `longestServerWait: .seconds(30)`) applies **only before the committed output barrier** (the first caller-visible text, reasoning, or tool-call event); once output begins, errors propagate immediately without retrying.

## Documentation & Contributing

- **API Reference (DocC)**: [Swift Package Index Documentation](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
- **Architecture & Invariants**: [CONTRIBUTING.md](CONTRIBUTING.md) and [Architecture Decision Records](docs/adr/)
- **Domain Glossary**: [GLOSSARY.md](GLOSSARY.md)
- **Security Policy**: [SECURITY.md](SECURITY.md)
- **Code of Conduct**: [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)

### Local Verification

Run the offline test suite (100% offline, zero network calls) or the full verification suite (static guardrails, strict `swift format`, offline tests, Release build, and DocC `--warnings-as-errors`):

```bash
swift test
./scripts/check.sh
```

<details>
<summary>Running optional gated live smoke tests</summary>

Live tests under `Tests/RemoteFoundationModelsTests/Live/` are tagged with `@Tag(.liveNetwork)` and skipped by default. Enable them explicitly with `RFM_LIVE_TESTS=1`:

```bash
# OpenAI Chat Completions & Responses + listModels + image attachment
RFM_LIVE_TESTS=1 \
RFM_LIVE_OPENAI_API_KEY="sk-..." \
swift test --filter OpenAILiveSmokeTests

# Google Gemini Interactions + native listModels + image attachment
RFM_LIVE_TESTS=1 \
RFM_LIVE_GEMINI_API_KEY="AIza..." \
RFM_LIVE_GEMINI_MODEL="gemini-2.5-flash" \
swift test --filter GeminiLiveSmokeTests

# Third-party / local OpenAI Responses gateway (OpenRouter, Ollama, vLLM)
# Omit RFM_LIVE_RESPONSES_API_KEY for unauthenticated local servers (uses .none; never falls back to RFM_LIVE_OPENAI_API_KEY)
RFM_LIVE_TESTS=1 \
RFM_LIVE_RESPONSES_BASE_URL="http://localhost:11434/v1" \
RFM_LIVE_RESPONSES_MODEL="qwen3:8b" \
swift test --filter ResponsesGatewayLiveSmokeTests
```

Optional overrides: `RFM_LIVE_OPENAI_BASE_URL`, `RFM_LIVE_OPENAI_MODEL`, `RFM_LIVE_GEMINI_BASE_URL`, `RFM_LIVE_GEMINI_MODEL`, `RFM_LIVE_RESPONSES_API_KEY`.

</details>

## License

Copyright 2026 Jian Gao. Licensed under the [Apache License, Version 2.0](LICENSE).
