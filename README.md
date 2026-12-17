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
- **Privacy-first defaults (configurable when needed)**: Ephemeral `URLSession` pools (no cookies or disk cache), cross-origin redirect refusal, sanitized request observers, EXIF/GPS-free image encoding, and server-side history storage disabled by default.
- **Deterministic structured output & tool calling**: Explicit `schemaEncoding` (`OpenAISchemaEncoding`: `.strict`, `.portable`, `.jsonObject`; `GeminiSchemaEncoding`: `.strict`, `.portable`) with full client-side `@Guide` validation for both structured outputs and tool call arguments, automatic tool call/output pairing, and streaming reasoning replay.
- **Model discovery**: Built-in `ModelDiscoveryClient` for OpenAI-compatible `/models`, Google Gemini native `/{version}/models`, and custom discovery endpoints.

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

Every adapter conforms to `FoundationModels.LanguageModel` and works directly with `LanguageModelSession`.

### OpenAI Responses (`OpenAIResponsesModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let model = OpenAIResponsesModel(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey)
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

### OpenAI Chat Completions (`OpenAIChatCompletionsModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let model = OpenAIChatCompletionsModel(
  baseURL: OpenAIChatCompletionsModel.defaultBaseURL,
  modelID: "gpt-4.1",
  authentication: .apiKey(apiKey)
)

let session = LanguageModelSession(model: model)
for try await snapshot in session.streamResponse(to: Prompt("Write a haiku about Swift.")) {
  print(snapshot.content)
}
```

### Google Gemini Interactions (`GeminiInteractionsModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let model = GeminiInteractionsModel(
  baseURL: GeminiInteractionsModel.defaultBaseURL,
  modelID: "gemini-2.5-flash",
  authentication: .apiKey(geminiKey)
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(
  to: Prompt("Explain structured concurrency in one paragraph."),
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

<details>
<summary>Protocol-specific wire behavior & advanced options</summary>

- **OpenAI Responses (`OpenAIResponsesOptions`)**:
  - Requests `include: ["reasoning.encrypted_content"]` by default for reasoning continuity across turns.
  - Suppresses intermediate `commentary` phase messages during `@Generable` guided generation.
- **OpenAI Chat Completions (`OpenAIChatCompletionsOptions`)**:
  - Collision-safe parallel tool call assembly even when gateways reuse `index: 0`.
  - Extracts streaming `<think>...</think>` / `<thinking>...</thinking>` blocks (`extractsTaggedReasoning`) only when structured reasoning fields are absent, and replays same-origin reasoning across multi-dialect endpoints (`reasoningDialect: OpenAIChatReasoningDialect` supporting `reasoning_content`, `reasoning`, `reasoning_details`, and Google `thought_signature`).
- **Google Gemini Interactions (`GeminiInteractionsOptions`)**:
  - Smart URL normalization recognizes existing `v1` / `v1beta` / `v1alpha` / `/interactions` / `/openai` path suffixes without duplicating version segments.
  - Uses the native `steps` SSE protocol (`interaction.created`, `step.start`, `step.delta`, `step.stop`, `interaction.completed`, `requires_action`, `requires_continuation` bounded by `maxContinuations`, default `4`).
  - Preserves pure-signature `thought` steps (even with empty `summary`) in `Transcript.Entry.reasoning` and replays current-turn thoughts + signatures verbatim across tool rounds while pruning prior-turn reasoning by default (`replaysPriorTurnReasoning = false`).
  - Omits deprecated sampling parameters (`temperature`, `top_p`, `top_k`) by default unless `sendsDeprecatedSamplingParameters: true` is opted into for legacy Gemini 2.5 models.
  - Maps Gemini's separate thought counter to Apple's inclusive output convention (`output.totalTokenCount = total_output_tokens + total_thought_tokens`, `output.reasoningTokenCount = total_thought_tokens`). Pure tool turns (`requires_action`) attach usage to `.toolCalls` (falling back to `.reasoning`).
  - Serializes both structured output (`response_format: { "type": "text", "mime_type": "application/json", "schema": ... }`) and tool parameter schemas (`tools[].parameters`) using the configured `schemaEncoding` (`GeminiSchemaEncoding`: `.strict` by default, or `.portable`).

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

Configure wire **Schema Encoding** explicitly via `schemaEncoding` on model options (`OpenAISchemaEncoding` on `OpenAIResponsesOptions` / `OpenAIChatCompletionsOptions`, and `GeminiSchemaEncoding` on `GeminiInteractionsOptions`), applied consistently to both structured output and tool parameter schemas without runtime HTTP 400 guessing:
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

Before invoking `Tool.call(arguments:)`, all three adapters validate assembled tool call arguments client-side against each tool's original `@Guide` schema (throwing `GeneratedContent.ParsingError` on constraint violations, or `RemoteModelError.incompatibleEndpoint` on malformed OpenAI tool JSON). Orphaned tool calls and orphaned tool outputs are pruned automatically before encoding, and current-turn reasoning is preserved across multi-round tool loops while prior-turn reasoning is pruned by default (`replaysPriorTurnReasoning = false`).

### Native Image & Opt-In PDF Attachments

Pass images using standard `FoundationModels` `Attachment(cgImage)` / `Attachment(imageURL:)` segments:

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

> [!NOTE]
> On iOS / macOS / visionOS / watchOS 27.2+, all three models also implement `supportsDataAttachmentType(_:)` and support `DataAttachmentRepresentable` / `Transcript.DataAttachment` for images and opt-in inline PDFs.

`ImageEncoding` uses `CoreGraphics` and `ImageIO` (zero `UIKit` / `AppKit`) backed by a memory-pressure-aware LRU cache. By default (`ImageEncoding.default`), it downscales to `maxLongEdge: 2048`, bakes EXIF orientation upright, flattens alpha onto opaque sRGB white, strips 100% of EXIF/GPS/TIFF metadata, and encodes JPEG at `quality: 0.85`. Configure `imageEncoding` on model options to opt into lossless alpha-preserving PNG (`ImageEncoding.losslessPNG`, or `ImageEncoding(format: .png(backgroundColor: ...))` via `ImageEncoding.Format`), custom flattening backgrounds (e.g. `ImageEncoding.BackgroundColor.black`), unscaled full resolution (`maxLongEdge: nil`), explicit metadata retention (`ImageEncoding.MetadataPolicy`: `.stripAll`, `.preserveExcludingLocation`, `.preserveAll`), or raw-byte passthrough (`ImageEncoding.passthrough(allowedFormats:fallback:)`). OpenAI adapters serialize `data:<mimeType>;base64,...` URIs; `GeminiInteractionsModel` serializes native inline image blocks with raw Base64, `mime_type`, and optional `GeminiImageResolution`.

#### Opt-In Inline PDF Attachments (OS 27.2+)

Inline PDF prompt attachments (`UTType.pdf` via `Transcript.DataAttachment` / `DataAttachmentRepresentable`) are **disabled by default** (`pdfAttachments == nil`) across `OpenAIResponsesModel`, `OpenAIChatCompletionsModel`, and `GeminiInteractionsModel`. Opt in by configuring `pdfAttachments` with `PDFAttachmentOptions` on a model whose `capabilities` include `.vision`:

```swift
let pdfModel = OpenAIResponsesModel(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey),
  options: OpenAIResponsesOptions(
    pdfAttachments: .default // 10 MiB aggregate raw byte limit
  )
)
```

Key validation and privacy characteristics:
- **Validation before dispatch**: Accepted only in user `.prompt` entries (rejected in system instructions and paired `.toolOutput` entries). Each PDF must be non-empty and begin with the 5-byte `%PDF-` header, and the aggregate raw size of all retained PDFs in the request must not exceed `maxTotalBytes` (default `10 * 1024 * 1024`, checked before Base64 encoding; exact limit allowed). Violations throw `LanguageModelError.unsupportedTranscriptContent` before any HTTP request is sent.
- **Inline Base64 wire encoding**: Serialized inline as `input_file` (`OpenAIResponsesModel`), `file` (`OpenAIChatCompletionsModel`), or `document` with raw Base64 (`GeminiInteractionsModel`)—no Files API uploads or remote PDF URLs.
- **Privacy caveats**: Unlike `ImageEncoding`, original PDF bytes are sent verbatim without stripping PDF document metadata or embedded objects. Because adapters operate statelessly (`store: false` by default), PDFs kept in a `LanguageModelSession`'s transcript history are replayed inline on subsequent turns within that session and continue counting toward `maxTotalBytes`.
- **Observability**: `OutboundRequestSnapshot.hasPDFAttachments` flags requests containing inline PDFs independently of `hasImageAttachments`.

### Third-Party & Local OpenAI-Compatible Endpoints

Adapters default strictly to the official OpenAI protocol specifications without automatic runtime parameter stripping or error-message probing. When targeting local servers or OpenAI-compatible gateways that differ on specific wire parameters, configure those differences explicitly via static options:

```swift
// Local unauthenticated Chat Completions server (Ollama, LM Studio, vLLM)
let localModel = OpenAIChatCompletionsModel(
  baseURL: URL(string: "http://localhost:11434/v1")!,
  modelID: "qwen3:8b",
  authentication: .none,
  options: OpenAIChatCompletionsOptions(
    schemaEncoding: .portable,
    usesStrictToolSchemas: false,
    usesLegacyMaxTokens: true,
    includesStreamUsage: false
  )
)
```

#### Stateless Responses Gateways (OpenRouter, Ollama, vLLM)

`OpenAIResponsesModel` can target Responses-capable third-party and local gateways with `storagePolicy: .notStored` (`store: false`, never emitting `previous_response_id` or `conversation`) and explicit static switches such as `includesEncryptedReasoning`, `replaysItemIDs`, `usesStrictToolSchemas`, and `schemaEncoding`:

```swift
// OpenRouter Responses gateway (authenticated)
let openRouterResponses = OpenAIResponsesModel(
  baseURL: URL(string: "https://openrouter.ai/api/v1")!,
  modelID: "openai/gpt-5-mini",
  authentication: .apiKey(openRouterKey),
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)

// Local Ollama Responses endpoint (unauthenticated)
let ollamaResponses = OpenAIResponsesModel(
  baseURL: URL(string: "http://localhost:11434/v1")!,
  modelID: "qwen3:8b",
  authentication: .none,
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false,
    usesStrictToolSchemas: false
  )
)

// Local vLLM Responses endpoint (unauthenticated)
let vllmResponses = OpenAIResponsesModel(
  baseURL: URL(string: "http://localhost:8000/v1")!,
  modelID: "Qwen/Qwen3-8B",
  authentication: .none,
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)
```

> [!NOTE]
> The examples and offline tests cover endpoint resolution, stateless `store: false` payloads, explicit static wire options, and tool `call_id` round-trips, but do **not** certify live third-party gateway behavior or full Open Responses specification conformance. Verify against your target server with the gated `ResponsesGatewayLiveSmokeTests` command below.

### Model Discovery (`ModelDiscoveryClient`)

`ModelDiscoveryClient` is stateless and vendor-agnostic, supporting OpenAI-compatible `GET .../models`, Google Gemini native `GET .../{version}/models?pageSize=1000`, and custom endpoint escape hatches (`ModelDiscoveryCustomEndpoint`):

```swift
let client = ModelDiscoveryClient()

let openAIModels = try await client.listModels(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  protocol: .openAICompatible,
  authentication: .apiKey(openAIKey)
)

let geminiModels = try await client.listModels(
  baseURL: GeminiInteractionsModel.defaultBaseURL,
  protocol: .geminiNative(apiVersion: .v1beta),
  authentication: .apiKey(geminiKey)
)
```

Every `DiscoveredModel` exposes **tri-state `Bool?` capability flags** (`supportsVision`, `supportsToolCalling`, `supportsStructuredOutput`, `supportsReasoning`) so missing provider metadata remains `nil` rather than guessing `false`, alongside `rawMetadata: JSONObject?` for downstream enrichment.

## Authentication, Privacy & Observability

### Authentication (`RemoteAuthentication`) & Keyless Configurations

Every protocol's `Executor.Configuration` is an opaque `Hashable & Sendable` value containing **zero secrets and zero closures** (mirroring Apple's `SystemLanguageModel.Executor.Configuration`). Configure models directly through each `Model` initializer and its `Codable` options struct; credentials, transport, and observers live on the `Model`:

```swift
// Static API key (mapped automatically to `Authorization: Bearer` or `x-goog-api-key`)
RemoteAuthentication.apiKey("...")

// Lazy async Keychain / secret store lookup per request
RemoteAuthentication.apiKey {
  try await secretStore.loadAPIKey()
}

// Custom single header (static or async, e.g. Azure OpenAI `api-key`)
RemoteAuthentication.header(name: "api-key", value: "...")
RemoteAuthentication.header(name: "api-key") {
  try await secretStore.loadAzureKey()
}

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
> `OutboundRequestObserver` strips standard sensitive headers (`Authorization`, `x-goog-api-key`, `x-api-key`, `api-key`, `Cookie`, etc.) and custom headers supplied through `RemoteAuthentication` (such as `.header` or `.headers`) from `OutboundRequestSnapshot.headers`. Always supply custom proxy credentials via `RemoteAuthentication` rather than `extraHeaders`—non-standard headers in `extraHeaders` remain visible to the observer, and `snapshot.url` and `snapshot.bodyData` are preserved verbatim for request inspection. Never put credentials in `extraHeaders`, URL query parameters, or request bodies if your observer logs them.

### Token Usage, Request Observation & Custom Transport

Attach `tokenUsageObserver` to track input, output, cached input, and reasoning tokens per inference attempt—including attempts whose output later fails client-side `@Guide` validation—and `outboundRequestObserver` to inspect sanitized outbound requests:

```swift
let model = OpenAIResponsesModel(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey),
  outboundRequestObserver: { snapshot in
    // Standard sensitive headers and RemoteAuthentication headers are stripped (url and bodyData remain intact).
    print(
      snapshot.method,
      snapshot.url,
      "hasImages:", snapshot.hasImageAttachments,
      "hasPDFs:", snapshot.hasPDFAttachments
    )
  },
  tokenUsageObserver: { usage in
    print(
      "in=\(usage.inputTokens) out=\(usage.outputTokens)",
      "cached=\(usage.cachedInputTokens) reasoning=\(usage.reasoningTokens)"
    )
  }
)
```

All models and `ModelDiscoveryClient` accept any `HTTPTransport: Sendable` (defaulting to `URLSessionHTTPTransport.shared`), with built-in transport and streaming protections:
- **Configurable `URLSessionHTTPTransport.Configuration`**: Customize `URLSessionConfiguration` (`configureSession` for proxies, `waitsForConnectivity`, TLS settings, or caching), handle task-level TLS pinning / mTLS / HTTP challenges (`authenticationChallengeHandler`), and tune `redirectPolicy` (`.sameOrigin`, `.followCrossOriginStrippingCredentials`, `.refuseAll`, `.custom`), `maxRedirects`, and `maxErrorBodyBytes` without re-implementing `HTTPTransport`.
- **Frame-level SSE idle watchdog**: Enforced across all three streaming inference models regardless of `HTTPTransport`, using `ContinuousClock` (`sseIdleTimeout` on model options, default `60s`) and resetting only on real SSE frames (ignoring `: keep-alive` comments).
- **Bounded error body reads**: Caps non-2xx error payload reads (`maxErrorBodyBytes`, default `65_536`) across both unary and streaming paths and cancels the underlying transfer immediately.

### Privacy & Security by Default

- **Zero-persistence `URLSession` pools**: Ephemeral configurations pooled by timeout bucket with `urlCache = nil` and disabled cookie/credential storage by default (customizable via `URLSessionHTTPTransport.Configuration.configureSession`).
- **Same-origin redirect guard**: Preserves authentication headers across same-origin 30x redirects and refuses cross-origin redirects with `RemoteModelError.redirectRefused` by default (configurable via `URLSessionHTTPTransport.RedirectPolicy`).
- **Sanitized request observation**: `OutboundRequestObserver` strips standard sensitive headers and custom headers supplied via `RemoteAuthentication` before invoking callbacks (leaving non-standard `extraHeaders`, `url`, and `bodyData` intact for inspection—pass custom credentials through `RemoteAuthentication` rather than `extraHeaders`).
- **Metadata-free images (opt-in raw PDFs)**: `ImageEncoding` strips 100% of EXIF, GPS, and TIFF metadata by default before upload (opt-in retention or raw passthrough available via `ImageEncoding`); opt-in inline PDFs (`PDFAttachmentOptions`) are transmitted verbatim without stripping original PDF document metadata.
- **No server-side history storage**: Sends `"store": false` by default (`ServerStoragePolicy.notStored`) on OpenAI Responses and Gemini Interactions.

To report a security issue privately, see [SECURITY.md](SECURITY.md).

## Error Handling & Retries

Inference adapters classify errors into two layers so callers can handle standard `FoundationModels` semantics first and inspect structured transport/provider diagnostics when needed (while `ModelDiscoveryClient` stays `FoundationModels`-independent and throws `RemoteModelError`, transport errors such as `URLError`, or `CancellationError`):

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
