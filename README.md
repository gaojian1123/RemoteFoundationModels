# RemoteFoundationModels

[![CI](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml/badge.svg)](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![DocC Documentation](https://img.shields.io/badge/DocC-Documentation-blue)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
[![Latest Release](https://img.shields.io/github/v/release/gaojian1123/RemoteFoundationModels)](https://github.com/gaojian1123/RemoteFoundationModels/releases)
[![License](https://img.shields.io/github/license/gaojian1123/RemoteFoundationModels)](LICENSE)

Drop-in Apple OS 27 `FoundationModels` (`LanguageModel` & `LanguageModelExecutor`) adapters for OpenAI, Google Gemini, Anthropic, and compatible inference servers.

Plug any supported remote model straight into `LanguageModelSession` using the same `Prompt`, `@Generable`, `Tool`, streaming, reasoning, and native image attachment APIs as on-device Apple Intelligence—with zero external package dependencies and zero `UIKit` / `AppKit` imports.

## Highlights

- **Native `FoundationModels` ergonomics**: Single-module `import RemoteFoundationModels` exposes all adapters, model discovery, image encoding, and transport types under Swift 6 strict concurrency.
- **Cross-platform Apple OS 27.0+**: Runs identically across iOS, macOS, visionOS, and watchOS using `CoreGraphics` and `ImageIO` (no `UIKit` / `AppKit`).
- **Privacy-first defaults (configurable when needed)**: Ephemeral `URLSession` pools (no cookies or disk cache), cross-origin redirect refusal, sanitized request observers, EXIF/GPS-free image encoding, and server-side history storage disabled by default.
- **Resilient structured output & tool calling**: Multi-tier JSON Schema fallback with full client-side `@Guide` validation, automatic tool call/output pairing, and streaming reasoning replay.
- **Model discovery**: Built-in `ModelDiscoveryClient` for OpenAI-compatible, Gemini, Anthropic, and custom discovery endpoints.

## Choosing a Protocol

| Model | Endpoint | Default Auth Header | Best For |
| --- | --- | --- | --- |
| `OpenAIResponsesModel` | `POST .../responses` | `Authorization: Bearer` | Modern OpenAI models (`gpt-5`, reasoning models) |
| `OpenAIChatCompletionsModel` | `POST .../chat/completions` | `Authorization: Bearer` | OpenAI-compatible gateways & local servers (OpenRouter, Azure, Ollama, vLLM, LM Studio) |
| `GeminiInteractionsModel` | `POST .../{version}/interactions` | `x-goog-api-key` | Google Gemini models via the native Interactions API |
| `AnthropicMessagesModel` | `POST .../v1/messages` | `x-api-key` | Claude and Messages-compatible gateways |

## Requirements

- Swift 6.4+
- Xcode 27.0+ (Xcode 27.2+ for `Transcript.DataAttachment` support)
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
import Foundation
import FoundationModels
import RemoteFoundationModels

let model = OpenAIResponsesModel(
  baseURL: URL(string: "https://api.openai.com/v1")!,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey)
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

### OpenAI Chat Completions (`OpenAIChatCompletionsModel`)

```swift
import Foundation
import FoundationModels
import RemoteFoundationModels

let model = OpenAIChatCompletionsModel(
  baseURL: URL(string: "https://api.openai.com/v1")!,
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
  modelID: "gemini-2.5-flash",
  authentication: .apiKey(geminiKey) // Defaults to GeminiInteractionsModel.defaultBaseURL (`v1beta`)
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(
  to: Prompt("Explain structured concurrency in one paragraph."),
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

### Anthropic Messages (`AnthropicMessagesModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let model = AnthropicMessagesModel(
  modelID: "claude-sonnet-4-6",
  authentication: .apiKey(anthropicKey),
  options: .init(
    thinking: .adaptive(display: .summarized),
    promptCaching: .systemPrefix(ttl: .oneHour)
  )
)
let session = LanguageModelSession(model: model, instructions: "Keep answers concise.")
let response = try await session.respond(
  to: "Explain actors in Swift.",
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

Both options in the example are **opt-in**. `reasoningLevel` sets `output_config.effort` alongside any structured `format`; it doesn't turn on thinking. Signed blocks, even those with empty thinking text, and redacted blocks replay only with the same endpoint, protocol and model. Set `promptCaching` to `.automatic()` for a moving breakpoint or `.systemPrefix(ttl: .oneHour)` to cache through the system instructions only. The default TTL when enabled is `.fiveMinutes`. Cache writes can cost extra.

<details>
<summary>Protocol-specific wire behavior & advanced options</summary>

- **Anthropic Messages (`AnthropicMessagesOptions`)**:
  - Uses `anthropic-version: 2026-10-21` and omits removed sampling fields. For an older gateway, set `apiVersion: .v20230601`. Set `baseURL` to the gateway root or its `/v1` prefix. `GenerationOptions.maximumResponseTokens` overrides `defaultMaxTokens` (4096).
  - Empty or whitespace-only prompts without attachments fail locally with `LanguageModelError.unsupportedTranscriptContent`. When replaying a user message with tool results, Messages places those results before ordinary content.
  - Requests `strict: true` on client tools. Only `.adaptive` removes an explicitly rejected tool `strict` field. Before dispatching a batch, the executor checks that every tool is enabled and its arguments are JSON objects. The tool handles semantic errors so the model can correct them. In guided generation with tools enabled, text is buffered until the stop reason is known. Tool-round commentary is replayed in order, not parsed as the final JSON answer.
  - Supports client tools, not server-tool continuation (`pause_turn` fails with `incompatibleEndpoint`). Refusals and context overflow surface as `LanguageModelError`. A token limit can return partial plain text but never a successful truncated structured answer. Completed message usage is reported once before validation; cached reads and writes count toward total input, only reads count as cache hits.

- **OpenAI Responses (`OpenAIResponsesOptions`)**:
  - Requests `include: ["reasoning.encrypted_content"]` by default for reasoning continuity across turns.
  - Suppresses intermediate `commentary` phase messages during `@Generable` guided generation.
- **OpenAI Chat Completions (`OpenAIChatCompletionsOptions`)**:
  - Collision-safe parallel tool call assembly even when gateways reuse `index: 0`.
  - Extracts streaming `<think>...</think>` blocks only when structured reasoning fields are absent, and replays same-origin reasoning across multi-dialect endpoints (`reasoning_content`, `reasoning`, `reasoning_details`, Google `thought_signature`).
- **Google Gemini Interactions (`GeminiInteractionsOptions`)**:
  - Smart URL normalization recognizes existing `v1` / `v1beta` / `v1alpha` / `/interactions` / `/openai` path suffixes without duplicating version segments.
  - Uses the native `steps` SSE protocol (`interaction.created`, `step.start`, `step.delta`, `step.stop`, `interaction.completed`, `requires_action`, `requires_continuation` bounded by `maxContinuations`, default `4`).
  - Preserves pure-signature `thought` steps (even with empty `summary`) in `Transcript.Entry.reasoning` and replays current-turn thoughts + signatures verbatim across tool rounds while pruning prior-turn reasoning by default (`replaysPriorTurnReasoning = false`).
  - Omits deprecated sampling parameters (`temperature`, `top_p`, `top_k`) by default unless `sendsDeprecatedSamplingParameters: true` is opted into for legacy Gemini 2.5 models.
  - Maps Gemini's separate thought counter to Apple's inclusive output convention (`output.totalTokenCount = total_output_tokens + total_thought_tokens`, `output.reasoningTokenCount = total_thought_tokens`). Pure tool turns (`requires_action`) attach usage to `.toolCalls` (falling back to `.reasoning`).
  - Serializes structured output via `response_format: { "type": "text", "mime_type": "application/json", "schema": ... }` with Tier 1 → Tier 2 `portableSchema` fallback (never falling back to `json_object`).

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

All adapters enforce an automatic **Structured Output Tier** ladder before the first visible output:
1. **Tier 1 (Strict JSON Schema)**: Sends the normalized schema. Messages preserves optional fields in both tiers and moves [unsupported numeric, length, and array bounds](https://platform.claude.com/docs/en/build-with-claude/structured-outputs#json-schema-limitations) into descriptions for output and tool schemas, keeping supported constraints such as `minItems: 1`.
2. **Tier 2 (`portableSchema`)**: On HTTP 400 schema-keyword rejection, automatically strips unsupported constraint keywords into prose descriptions and retries once (enabled by default).
3. **Tier 3 (`json_object`, OpenAI opt-in)**: Available on OpenAI adapters via `allowsJSONObjectFallback: true`.

Every tier validates the **final structured answer** against the original `@Guide` constraints, throwing `GeneratedContent.ParsingError` on violations or truncated JSON. Messages switches output and tool schemas together on a constraint rejection, but never silently drops `output_config.format`.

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

Orphaned tool calls and orphaned tool outputs are pruned automatically before encoding, and current-turn reasoning is preserved across multi-round tool loops while prior-turn reasoning is pruned by default (`replaysPriorTurnReasoning = false`).

### Native Image Attachments

Pass images using standard `FoundationModels` `Attachment(cgImage)` / `Attachment(imageURL:)` segments:

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

> [!NOTE]
> On iOS / macOS / visionOS / watchOS 27.2+ (built with Xcode 27.2+), all four models also implement `supportsDataAttachmentType(_:)` and support `DataAttachmentRepresentable` / `Transcript.DataAttachment`.

`ImageEncoding` uses `CoreGraphics` and `ImageIO` (zero `UIKit` / `AppKit`) backed by a memory-pressure-aware LRU cache. By default (`ImageEncoding.default`), it downscales to `maxLongEdge: 2048`, bakes EXIF orientation upright, flattens alpha onto opaque sRGB white, strips 100% of EXIF/GPS/TIFF metadata, and encodes JPEG at `quality: 0.85`. Configure `imageEncoding` on model options to opt into lossless alpha-preserving PNG (`ImageEncoding.losslessPNG` / `.png(backgroundColor:)`), custom flattening backgrounds (e.g. `.black`), unscaled full resolution (`maxLongEdge: nil`), explicit metadata retention (`MetadataPolicy`: `.stripAll`, `.preserveExcludingLocation`, `.preserveAll`), or raw-byte passthrough (`ImageEncoding.passthrough(allowedFormats:fallback:)`). OpenAI adapters serialize `data:<mimeType>;base64,...` URIs; `GeminiInteractionsModel` serializes native inline image blocks with raw Base64, `mime_type`, and optional `GeminiImageResolution`.

### Inline PDF prompts (OS 27.2+)

On a vision-capable model that accepts PDF inputs, set `pdfAttachments: .init()` in its options. All four adapters default to **disabled**. With Xcode 27.2+ and a 27.2+ deployment target:

```swift
import Foundation
import FoundationModels
import RemoteFoundationModels
import UniformTypeIdentifiers

struct PDF: DataAttachmentRepresentable {
  let transcriptRepresentation: Transcript.DataAttachment
  init(_ attachment: Transcript.DataAttachment) { transcriptRepresentation = attachment }
}

let model = OpenAIResponsesModel(
  baseURL: URL(string: "https://api.openai.com/v1")!,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey),
  options: .init(pdfAttachments: .init(maxTotalBytes: 10 * 1024 * 1024))
)
let document = PDF(.init(contentType: .pdf, content: pdfBytes))
let prompt = Prompt {
  "Summarize this receipt."
  Attachment(document).label("Receipt")
}
let result = try await LanguageModelSession(model: model).respond(to: prompt)
```

The default limit when enabled is **10 MiB of original PDF bytes per request**, including retained prompts, before Base64 expansion. Disabled inputs, missing `.vision`, non-prompt attachments, missing `%PDF-` headers, and over-limit PDFs fail locally with `LanguageModelError.unsupportedTranscriptContent`. A header check doesn't validate the whole file. No Files API, remote URL or PDF conversion is involved. Original bytes, including metadata and annotations, are sent again when replaying history. Provider and gateway limits still apply.

### Third-Party & Local Gateways (`CompatibilityPolicy.adaptive`)

OpenAI adapters default to `CompatibilityPolicy.strict`. When targeting local servers or non-conformant OpenAI-compatible gateways, opt into `.adaptive` to learn and cache endpoint capability downgrades (parameter stripping, non-streaming tool fallback, unsupported tool latching) before the first visible output:

```swift
// Local unauthenticated server (Ollama, LM Studio, vLLM)
let localModel = OpenAIChatCompletionsModel(
  baseURL: URL(string: "http://localhost:11434/v1")!,
  modelID: "qwen3:8b",
  authentication: .none,
  options: OpenAIChatCompletionsOptions(compatibilityPolicy: .adaptive)
)

// Third-party gateway with read-only compatibility event logging
let gatewayModel = OpenAIChatCompletionsModel(
  baseURL: URL(string: "https://openrouter.ai/api/v1")!,
  modelID: "openai/gpt-4.1",
  authentication: .apiKey(openRouterKey),
  options: OpenAIChatCompletionsOptions(compatibilityPolicy: .adaptive),
  compatibilityEventObserver: { event in
    print("Compatibility adjustment:", event.reason)
  }
)
```

For stateless **Responses** calls, choose a model served by the target endpoint and use its own credentials:

```swift
let responses = OpenAIResponsesModel(
  baseURL: URL(string: "http://localhost:11434/v1")!,
  modelID: "qwen3:8b",
  authentication: .none,
  options: .init(compatibilityPolicy: .adaptive)
)
```

Use `https://openrouter.ai/api/v1` with `.apiKey(openRouterKey)` for [OpenRouter](https://openrouter.ai/docs/api/api-reference/responses/create-a-response), `http://localhost:11434/v1` for [Ollama](https://docs.ollama.com/api/openai-compatibility), or `http://localhost:8000/v1` for a local [vLLM](https://docs.vllm.ai/en/stable/serving/online_serving/) server. Use `.none` only for an unauthenticated server. Offline examples check URL routing, authentication, stateless tool replay, and rejection of optional fields. They do not certify live model support or full Open Responses conformance. `.adaptive` never enables storage to satisfy a gateway.

### Model Discovery (`ModelDiscoveryClient`)

`ModelDiscoveryClient` supports OpenAI-compatible, Gemini, Anthropic and custom (`ModelDiscoveryCustomEndpoint`) discovery:

```swift
let client = ModelDiscoveryClient()

let openAIModels = try await client.listModels(
  baseURL: URL(string: "https://api.openai.com")!,
  protocol: .openAICompatible,
  authentication: .apiKey(openAIKey)
)

let geminiModels = try await client.listModels(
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

Anthropic discovery requests `/v1/models?limit=1000` and follows `after_id`. Use `.anthropic(apiVersion: .v20230601)` for the older version. `lifecycle` determines the status, not the retirement date. `supportsToolCalling` stays `nil` because server tools aren't evidence of client tool support. When updating exhaustive switches, handle `ModelDiscoveryProtocol.anthropic`, `ModelDiscoveryAuthStyle.anthropicAPIKey` and `DiscoveredModel.LifecycleStatus.retired`.

Every `DiscoveredModel` exposes **tri-state `Bool?` capability flags** (`supportsVision`, `supportsToolCalling`, `supportsStructuredOutput`, `supportsReasoning`) so missing provider metadata remains `nil` rather than guessing `false`, alongside `rawMetadata: JSONObject?` for downstream enrichment.

## Authentication, Privacy & Observability

### Authentication (`RemoteAuthentication`) & Keyless Configurations

Every protocol's `Executor.Configuration` is a pure `Hashable & Sendable` value containing **zero secrets and zero closures**. Credentials, transport, and observers live on the `Model`:

```swift
// Static API key (mapped to `Authorization: Bearer`, `x-goog-api-key` or `x-api-key`)
RemoteAuthentication.apiKey("...")

// Lazy async Keychain / secret store lookup per request
RemoteAuthentication.apiKeyProvider {
  try await secretStore.loadAPIKey()
}

// Custom single header (e.g. Azure OpenAI `api-key`)
RemoteAuthentication.header(name: "api-key") {
  try await secretStore.loadAzureKey()
}

// Multi-header proxy gateway authentication
RemoteAuthentication.headersProvider {
  ["X-Gateway-Token": token, "X-Tenant-ID": tenant]
}

// Local unauthenticated servers (Ollama, vLLM, LM Studio)
RemoteAuthentication.none
```

For a distributed app, keep long-lived provider keys on your backend. Use `.apiKeyProvider` when the backend accepts the protocol's native header. For a Messages proxy that expects a short-lived bearer token instead of `x-api-key`, have your app's `Sendable` token provider refresh it when needed:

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

Put credentials in `authentication`, not in `extraHeaders` or the URL. Observers strip authentication headers, **not the URL or `bodyData`**. Avoid logging request bodies, which may contain prompts, images and entire PDFs.

### Token Usage, Request Observation & Custom Transport

Attach `tokenUsageObserver` to track input, output, cached input, and reasoning tokens per inference attempt—including attempts whose output later fails client-side `@Guide` validation—and `outboundRequestObserver` to inspect sanitized outbound requests:

```swift
let model = OpenAIResponsesModel(
  baseURL: URL(string: "https://api.openai.com/v1")!,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey),
  outboundRequestObserver: { snapshot in
    // All authentication headers are unconditionally stripped.
    print(snapshot.method, "hasImages:", snapshot.hasImageAttachments, "hasPDFs:", snapshot.hasPDFAttachments)
  },
  tokenUsageObserver: { usage in
    print(
      "in=\(usage.inputTokens) out=\(usage.outputTokens)",
      "cached=\(usage.cachedInputTokens) reasoning=\(usage.reasoningTokens)"
    )
  }
)
```

All models and `ModelDiscoveryClient` accept any `HTTPTransport: Sendable` (defaulting to `URLSessionHTTPTransport.shared`), featuring:
- **Configurable `URLSessionHTTPTransport.Configuration`**: Customize `URLSessionConfiguration` (`configureSession` for proxies, `waitsForConnectivity`, TLS settings, or caching), handle TLS pinning / mTLS / HTTP challenges (`authenticationChallengeHandler`), and tune `redirectPolicy` (`.sameOrigin`, `.followCrossOriginStrippingCredentials`, `.refuseAll`, `.custom`), `maxRedirects`, and `maxErrorBodyBytes` without re-implementing `HTTPTransport`.
- **Frame-level SSE idle watchdog**: Uses `ContinuousClock` (`sseIdleTimeout`, default `60s`) and resets only on real SSE frames (ignoring `: keep-alive` comments).
- **Bounded error body reads**: Caps error payload reads (`maxErrorBodyBytes`, default `65_536`) across both unary and streaming paths and cancels the underlying transfer immediately.

### Privacy & Security by Default

- **Zero-persistence `URLSession` pools**: Ephemeral configurations pooled by timeout bucket with `urlCache = nil` and disabled cookie/credential storage by default (customizable via `URLSessionHTTPTransport.Configuration.configureSession`).
- **Same-origin redirect guard**: Preserves authentication headers across same-origin 30x redirects and refuses cross-origin redirects with `RemoteModelError.redirectRefused` by default (configurable via `URLSessionHTTPTransport.RedirectPolicy`).
- **Sanitized request observation**: `OutboundRequestObserver` unconditionally strips standard and custom authentication headers before invoking callbacks.
- **Metadata-free images**: `ImageEncoding` strips 100% of EXIF, GPS, and TIFF metadata by default before upload (opt-in retention or raw passthrough available via `ImageEncoding`).
- **No server-side history storage**: Sends `"store": false` by default (`ServerStoragePolicy.notStored`) on OpenAI Responses and Gemini Interactions.

To report a security issue privately, see [SECURITY.md](SECURITY.md).

## Error Handling & Retries

Errors are classified into two layers so callers can handle standard `FoundationModels` semantics first and inspect structured transport/provider diagnostics when needed:

| Layer | Error Types | Notes |
| --- | --- | --- |
| **Apple `FoundationModels`** | `LanguageModelError.rateLimited`, `.timeout`, `.contextSizeExceeded`, `.guardrailViolation`, `.refusal`, `.unsupportedCapability`, `.unsupportedTranscriptContent`, `.unsupportedGenerationGuide`, `GeneratedContent.ParsingError`, `CancellationError` | Honors `Retry-After`, `retry-after-ms`, and `google.rpc.RetryInfo`; `CancellationError` is strictly propagated and never retried. |
| **Structured `RemoteModelError`** | `missingCredentials`, `unauthorized`, `forbidden`, `quotaExceeded`, `incompatibleEndpoint`, `streamInterrupted`, `redirectRefused`, `authenticationChallengeCancelled`, `networkUnavailable`, `serverError`, `httpError` | Exposes `statusCode`, `providerCode`, `retryAfter`, `isRetryable`, and `isQuotaExhausted`. |

Key reliability guarantees:
- **Quota before throttling**: `RemoteModelError.quotaExceeded` (HTTP 402, `insufficient_quota`, `RESOURCE_EXHAUSTED`, spend limits) is **always classified before HTTP 429** so depleted accounts fail fast instead of retrying.
- **Pre-commit retries only**: `RetryPolicy` (default `maxRetries: 2` with exponential backoff and jitter) applies **only before the first visible channel event**; once streaming output begins, errors propagate immediately without retrying.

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

# Anthropic Messages: text, @Generable, discovery, and a synthetic image
RFM_LIVE_TESTS=1 RFM_LIVE_ANTHROPIC_API_KEY="$ANTHROPIC_API_KEY" \
swift test --filter AnthropicLiveSmokeTests

# Only the selected Responses endpoint. Leave the dedicated key empty for a local unauthenticated server.
RFM_LIVE_TESTS=1 RFM_LIVE_RESPONSES_BASE_URL="http://localhost:11434/v1" \
RFM_LIVE_RESPONSES_MODEL="qwen3:8b" RFM_LIVE_RESPONSES_API_KEY="" \
swift test --filter ResponsesGatewayLiveSmokeTests
```

Optional overrides: `RFM_LIVE_OPENAI_BASE_URL`, `RFM_LIVE_OPENAI_MODEL`, `RFM_LIVE_GEMINI_BASE_URL`, `RFM_LIVE_GEMINI_MODEL`, `RFM_LIVE_ANTHROPIC_BASE_URL`, `RFM_LIVE_ANTHROPIC_MODEL`. Live requests may incur charges. The gateway suite never uses `RFM_LIVE_OPENAI_API_KEY`.

</details>

## License

Copyright 2026 Jian Gao. Licensed under the [Apache License, Version 2.0](LICENSE).
