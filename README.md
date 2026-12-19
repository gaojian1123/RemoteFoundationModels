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
- **Deterministic structured output & tool calling**: Choose `.normalized` or `.reduced` schemas, or `.jsonObject` on OpenAI-compatible models. The adapters validate outputs and tool arguments against the original `@Guide` constraints.
- **Typed endpoints**: `RemoteEndpoint<API>` shares authentication, headers, transport and discovery within a protocol family. Swift rejects mismatched model and endpoint types.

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

Every adapter conforms to `FoundationModels.LanguageModel`. Pick a protocol family, then supply the model ID. Omit `baseURL` to use the official endpoint without `try`. Swift infers the generic argument; use `OpenAIEndpoint` or `GeminiEndpoint` when spelling out the type. Discovery is optional.

### OpenAI Responses (`OpenAIResponsesModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint.openAI(authentication: .apiKey(apiKey))
let model = OpenAIResponsesModel(id: "gpt-5", endpoint: endpoint)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

### OpenAI Chat Completions (`OpenAIChatCompletionsModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint.openAI(authentication: .apiKey(apiKey))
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

let endpoint = RemoteEndpoint.gemini(authentication: .apiKey(geminiKey))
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
  - Replays same-origin encrypted reasoning and item IDs. For servers such as [Meta](https://dev.meta.ai/docs/protocols/responses#reasoning-items), set `requestsEncryptedReasoning: true` to request `include: ["reasoning.encrypted_content"]`. All schema encodings combine structured output into one result while retaining individual messages in order for replay.
  - Suppresses intermediate `commentary` phase messages during `@Generable` guided generation.
- **OpenAI Chat Completions (`OpenAIChatCompletionsModel.Options`)**:
  - Collision-safe parallel tool call assembly even when gateways reuse `index: 0`.
  - Treats `<think>` and `<thinking>` as literal text by default. Enable `compatibility.extractsTaggedReasoning` to split leading blocks when structured reasoning is absent. `reasoningReplay` independently controls outgoing `reasoning_content`, `reasoning`, `reasoning_details` and Google thought signatures.
- **Google Gemini Interactions (`GeminiInteractionsModel.Options`)**:
  - Discovery and Interactions use the same endpoint version (`.v1beta` by default, or `.v1`).
  - Uses the native `steps` SSE protocol (`interaction.created`, `step.start`, `step.delta`, `step.stop`, `interaction.completed`, `requires_action`, `requires_continuation` bounded by `maxContinuations`, default `4`).
  - Replays all same-origin `thought` steps, including earlier turns, separate text and image summary blocks, and signatures with no summary. `thinkingSummaries` and `ContextOptions.reasoningLevel` control different things.
  - Rejects explicit `temperature` and `samplingMode` before authentication. Token limits, tool selection and reasoning level remain available.
  - `functionCallArguments: .streamingPreview` requires `.v1beta` and a supporting model. Only turns with active functions request fragments. Tools still wait for validated arguments and successful completion.
  - Maps Gemini's separate thought counter to Apple's inclusive output convention (`output.totalTokenCount = total_output_tokens + total_thought_tokens`, `output.reasoningTokenCount = total_thought_tokens`). Pure tool turns (`requires_action`) attach usage to `.toolCalls` (falling back to `.reasoning`).
  - `cacheWrites: .off` requests no new implicit cache writes. It doesn't prevent reads of existing cached prefixes.

</details>

## Migrating endpoints and options

This is a breaking change with no compatibility layer. Replace `RemoteEndpoint(...)` with `RemoteEndpoint.openAI(...)` or `RemoteEndpoint.gemini(...)`. Use `try` only when passing `baseURL` explicitly. Select the **protocol**, not the provider: Google's OpenAI-compatible route uses `.openAI(...)`, not `.gemini(...)`. Replace `listModels(for: ...)` with `listModels()`.

**Check the model's `endpointURL` before switching over.** Both factories validate a supplied HTTP(S) address at creation, but never interpret, reject or deduplicate path suffixes. They preserve proxy prefixes and routing queries. Update stored URLs yourself:

| Intended request | `baseURL` | Factory |
| --- | --- | --- |
| `https://api.openai.com/v1/responses` | Omit (default includes `/v1`) | `.openAI` |
| `https://proxy.example/team/v1/chat/completions` | `https://proxy.example/team/v1` | `.openAI` |
| `https://proxy.example/team/v1/interactions` | `https://proxy.example/team` | `.gemini(apiVersion: .v1, …)` |

With a custom OpenAI host root, the adapter appends only the operation, **not** `/v1`. Supplying `/v1/responses` as the prefix yields `/v1/responses/responses`. Native Gemini always appends its version, so a prefix ending in `/v1` plus `.v1beta` yields `/v1/v1beta/interactions`.

Group `requestTimeout`, `sseIdleTimeout` and `retryPolicy` under `execution`; `imageEncoding` and `pdfAttachments` under `attachments`; and OpenAI tool settings under `tools`. Rename `.strict` to `.normalized` and `.portable` to `.reduced`. For example:

```swift
let execution = ExecutionPolicy(requestTimeout: .seconds(90), retryPolicy: .disabled)
let attachments = AttachmentPolicy(pdfAttachments: .default)
let options = OpenAIResponsesModel.Options(
  execution: execution, attachments: attachments, schemaEncoding: .reduced
)
```

Replace Responses `includesEncryptedReasoning` with `requestsEncryptedReasoning`. The default changes from `true` to `false`: use `true` to keep sending `include`. This doesn't change `reasoningScope` or `store: false`.

Remove `replaysItemIDs` from Responses and `sendsDeprecatedSamplingParameters` from Gemini. Native Gemini now supports only `.v1` and `.v1beta`, not `.v1alpha` or `.custom`. Applications must migrate any saved settings; see the [complete option mapping](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md#migrating-existing-configurations).

Both OpenAI adapters reject top-K sampling (`.random(top:seed:)`) before authentication. Both accept top-P; only Chat accepts a seed, which must fit in `Int64`. Unsupported requests throw `RemoteModelError.incompatibleEndpoint` rather than dropping the count, substituting top-P or changing the seed.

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
- **`.normalized` (default)**: Sends the normalized JSON Schema (`json_schema` with `strict: true` for OpenAI structured outputs). `tools.usesStrictToolSchemas` independently controls strict function arguments.
- **`.reduced`**: Keeps 13 structural keywords and folds selected constraints into `description` hints. Server support varies. OpenAI structured outputs still use `json_schema` with `strict: true`.
- **`.jsonObject` (`OpenAISchemaEncoding` only)**: Uses prompt-guided `json_object` and strips outer Markdown fences for structured outputs. Tool parameters use the reduced schema.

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

Each result pairs with one earlier call by tool name and ID. Unmatched calls and results are removed before encoding. The OpenAI adapters default to current-turn reasoning, including tool rounds. Chat applies that scope to tool signatures without dropping previous calls or results. To include previous turns, choose `reasoningReplay: .replay(scope: .allTurns)` on Chat or `reasoningScope: .allTurns` on Responses. Native Gemini always retains same-origin thoughts across turns.

Keep transcripts separate for each account and tenant. Replay identity excludes credentials, headers and URL queries, and treats equivalent path spellings such as `/a` and `/%61` as the same route.

### Native Image & Opt-In PDF Attachments

Pass images using standard `FoundationModels` `Attachment(cgImage)` / `Attachment(imageURL:)` segments (or, on OS 27.2+, `DataAttachmentRepresentable` / `Transcript.DataAttachment`, with `supportsDataAttachmentType(_:)` implemented on all three models):

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

`ImageEncoding` uses `CoreGraphics` and `ImageIO` with a memory-pressure-aware LRU cache. It bakes orientation upright, strips EXIF, GPS, TIFF and IPTC metadata, and disables embedded thumbnails. By default, it limits the long edge to 2048 pixels, flattens transparency onto white and encodes sRGB JPEG at quality 0.85. Set `attachments.imageEncoding` to `.losslessPNG` to retain alpha or use `ImageEncoding(format: .png, maxLongEdge: nil)` to also disable downscaling. Gemini's `imageResolution` controls server-side image tokenization, not the local encoder.

#### Opt-In Inline PDF Attachments (OS 27.2+)

Inline PDF prompt attachments (`UTType.pdf` via `Transcript.DataAttachment` / `DataAttachmentRepresentable`) are **disabled by default** (`attachments.pdfAttachments == nil`) across all adapters. Opt in on a model whose `capabilities` include `.vision`:

```swift
let pdfModel = OpenAIResponsesModel(
  id: "gpt-5",
  endpoint: .openAI(authentication: .apiKey(apiKey)),
  options: .init(attachments: .init(pdfAttachments: .default)) // 10 MiB aggregate raw byte limit
)
```

Key validation and privacy characteristics:
- **Validation before dispatch**: Accepted only in user `.prompt` entries (rejected in system instructions and paired `.toolOutput` entries). Each PDF must be non-empty and begin with the 5-byte `%PDF-` header, and the aggregate raw size of all retained PDFs in the request must not exceed `maxTotalBytes` (default `10 * 1024 * 1024`, checked before Base64 encoding; exact limit allowed). Violations throw `LanguageModelError.unsupportedTranscriptContent` before any HTTP request is sent.
- **Inline Base64 wire encoding**: Serialized inline as `input_file` (`OpenAIResponsesModel`), `file` (`OpenAIChatCompletionsModel`), or `document` with raw Base64 (`GeminiInteractionsModel`)—no Files API uploads or remote PDF URLs.
- **Privacy caveats**: Unlike `ImageEncoding`, original PDF bytes are sent verbatim without stripping PDF document metadata or embedded objects. PDFs kept in a `LanguageModelSession`'s transcript history are replayed inline on subsequent turns within that session and continue counting toward `maxTotalBytes`.

### Third-Party & Local OpenAI-Compatible Endpoints

Configure only the differences your server needs. For example, if a server emits tagged reasoning and doesn't enforce strict tool schemas:

```swift
let local = try RemoteEndpoint.openAI(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none)
let localModel = OpenAIChatCompletionsModel(
  id: "qwen3:8b",
  endpoint: local,
  options: .init(
    schemaEncoding: .reduced,
    tools: .init(usesStrictToolSchemas: false),
    compatibility: .init(extractsTaggedReasoning: true)
  )
)
```

#### Stateless Responses Gateways (OpenRouter, Ollama, vLLM)

`OpenAIResponsesModel` always sends `store: false`, never sends `previous_response_id` or `conversation`, and preserves returned item IDs separately from tool `call_id`. If the same local server supports Responses, reuse its endpoint:

```swift
let gatewayResponses = OpenAIResponsesModel(
  id: "qwen3:8b", endpoint: local, options: .init(tools: .init(usesStrictToolSchemas: false))
)
```

The gated `ResponsesGatewayLiveSmokeTests` checks a single prompt, not multi-turn compatibility. Verify reasoning and tool replay separately on your gateway.

### Model Discovery

List an OpenAI-compatible or native Gemini catalog using the same endpoint as inference. Each lookup has its own request timeout, retry policy, and page limit (20 by default).

```swift
let openAI = RemoteEndpoint.openAI(authentication: .apiKey(openAIKey))
let openAIModels = try await openAI.listModels()

let gemini = RemoteEndpoint.gemini(apiVersion: .v1beta, authentication: .apiKey(geminiKey))
let geminiModels = try await gemini.listModels(maxPages: 5)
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
let endpoint = try RemoteEndpoint.openAI(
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

`HTTPResponse` supplies asynchronous byte chunks and cancellation. The library collects discovery pages, parses inference streams, and reads at most 64 KiB of an HTTP error body. The SSE idle timeout (`execution.sseIdleTimeout`, 60 seconds by default) resets only on actual events, not `: keep-alive` comments.

### Privacy & Security by Default

- **Built-in transports**: Ephemeral sessions disable caching, cookies, and credential storage. Same-origin redirects preserve authentication; cross-origin redirects fail with `RemoteModelError.redirectRefused`. Replacement network stacks must enforce their own redirect and privacy policies.
- **Metadata-free images (opt-in raw PDFs)**: `ImageEncoding` always strips 100% of EXIF, GPS, TIFF, and IPTC metadata and disables embedded thumbnails before upload; opt-in inline PDFs (`PDFAttachmentOptions`) are transmitted verbatim without stripping original PDF document metadata.
- **Stateless requests**: OpenAI Responses and Gemini Interactions send `"store": false`. This is separate from Gemini's implicit prefix caching.
- **Replay metadata**: Responses citations and Gemini summary links omit URL credentials, queries and fragments. If redaction would change a signed Gemini thought, the adapter rejects the response rather than storing the private URL or rewriting signed content. This doesn't sanitize generated text.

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

Use full API prefixes for the OpenAI and Responses overrides, including `/v1` if required. Use the service root or proxy prefix without the API version for Gemini.

</details>

## License

Copyright 2026 Jian Gao. Licensed under the [Apache License, Version 2.0](LICENSE).
