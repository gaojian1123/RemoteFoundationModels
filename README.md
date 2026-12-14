# RemoteFoundationModels

Swift Package providing Apple OS 27 `FoundationModels` (`LanguageModel` & `LanguageModelExecutor`) adapters for three remote inference protocols, stateless model discovery, and cross-platform native image attachment encoding:

- **OpenAI Chat Completions API** (`OpenAIChatCompletionsModel`)
- **OpenAI Responses API** (`OpenAIResponsesModel`)
- **Google Gemini Interactions API** (`GeminiInteractionsModel`)

## Highlights

- **Zero `UIKit` / `AppKit` imports**: Built on cross-platform Apple system frameworks (`Foundation`, `FoundationModels`, `CoreGraphics`, `ImageIO`, `CryptoKit`, `UniformTypeIdentifiers`, `Synchronization`, `os`) so the same code runs across iOS, macOS, visionOS, and watchOS.
- **Cross-platform OS 27.0+ baseline**: Targets iOS 27.0+, macOS 27.0+, visionOS 27.0+, and watchOS 27.0+ under Swift 6.2 strict concurrency (`ExistentialAny`, `InternalImportsByDefault`, `MemberImportVisibility`, `NonisolatedNonsendingByDefault`), allowing full offline `LanguageModelSession` tests to run natively on macOS.
- **OS 27.2 conditional gating**: `Transcript.DataAttachment`, `Transcript.Entry.data`, and `supportsDataAttachmentType(_:)` are gated with `#if canImport(FoundationModels, _version: 2.1.14)` and `@available(..., 27.2, *)`.
- **Single-target ergonomics**: Importing `RemoteFoundationModels` exposes the entire unified public surface in a single module (with clean Swift Package Index / DocC documentation and no `@_exported` shim), keeping all internal implementation modules `internal` and guarding the public test surface with an explicit `@testable` allowlist in `./scripts/check.sh`.
- **Privacy & stateless defaults** (with explicit opt-in configuration when needed):
  - `ServerStoragePolicy.notStored` (`"store": false`) by default on OpenAI Responses and Gemini Interactions, never emitting `previous_response_id`, `previous_interaction_id`, or `background: true`.
  - Ephemeral `URLSession` pools (`urlCache = nil`, zero cookies/disk cache) with same-origin redirect authentication preservation and cross-origin redirect refusal (`RemoteModelError.redirectRefused`) by default, customizable via `URLSessionHTTPTransport.Configuration`.
  - `OutboundRequestObserver` unconditionally strips all authentication headers before invoking callbacks.
  - `ImageEncoding` strips 100% of EXIF/GPS/TIFF metadata and normalizes orientation to opaque sRGB JPEG by default, with configurable PNG alpha preservation, flattening backgrounds, unscaled encoding, metadata policies, and raw-byte passthrough.

## Requirements

- Swift 6.2+ (`swift-tools-version: 6.2`)
- Xcode 27.0+ (Xcode 27.2+ for `Transcript.DataAttachment` support)
- iOS 27.0+ / macOS 27.0+ / visionOS 27.0+ / watchOS 27.0+

## Installation

### Swift Package Manager (`Package.swift`)

```swift
dependencies: [
    .package(url: "https://github.com/gaojian1123/RemoteFoundationModels.git", from: "0.1.0"),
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

### Xcode

Open **File -> Add Package Dependencies...** and enter:

```text
https://github.com/gaojian1123/RemoteFoundationModels.git
```

## Quick Start

All three models conform to `FoundationModels.LanguageModel` and work directly with `LanguageModelSession` for text streaming, tool calling, `@Generable` structured output, reasoning, and native image attachments.

### 1. Google Gemini Interactions (`GeminiInteractionsModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let model = GeminiInteractionsModel(
    modelID: "gemini-2.5-flash",
    authentication: .apiKey(apiKey), // Sends `x-goog-api-key`
    options: GeminiInteractionsOptions(
        apiVersion: .v1beta,           // Default `.v1beta`; supports `.v1`, `.v1alpha`, `.custom(...)`
        storagePolicy: .notStored,     // Default: emits `"store": false`
        cacheControl: .providerDefault,// Use `.off` to emit `"cache_control": "off"`
        thinkingSummaries: .auto,      // Default `.auto`; use `.none` to suppress summaries
        imageResolution: .high,        // Optional inline image resolution (`.providerDefault`, `.low`, `.medium`, `.high`, `.ultraHigh`)
        maxContinuations: 4            // Default `4`; set `0` to disable `requires_continuation` loops
    )
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(
    to: Prompt("Explain structured concurrency in one paragraph."),
    contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

Key Gemini Interactions wire invariants:
- Smart URL normalization recognizes existing `v1` / `v1beta` / `v1alpha` / `/interactions` / `/openai` path suffixes without duplicating version segments.
- Uses the native `steps` SSE protocol (`interaction.created`, `step.start`, `step.delta`, `step.stop`, `interaction.completed`, `requires_action`, `requires_continuation`), preserving pure-signature `thought` steps (even with empty `summary`) in `Transcript.Entry.reasoning` and replaying current-turn thoughts + signatures verbatim across tool rounds while pruning prior-turn reasoning by default (`replaysPriorTurnReasoning = false`).
- Deprecated sampling parameters (`temperature`, `top_p`, `top_k`) are omitted by default unless `sendsDeprecatedSamplingParameters: true` is opted into for legacy Gemini 2.5 models.
- Usage maps Gemini's separate thought counter to Apple's inclusive output convention: `output.totalTokenCount = total_output_tokens + total_thought_tokens` and `output.reasoningTokenCount = total_thought_tokens`. Pure tool turns (`requires_action`) attach usage to `.toolCalls` (falling back to `.reasoning`).
- Structured output uses `response_format: { "type": "text", "mime_type": "application/json", "schema": ... }` with Tier 1 -> Tier 2 `portableSchema` fallback and client-side `GuideViolations` validation (never falling back to `json_object` or OpenAI compatibility paths).

### 2. OpenAI Chat Completions (`OpenAIChatCompletionsModel`)

```swift
import Foundation
import FoundationModels
import RemoteFoundationModels

let model = OpenAIChatCompletionsModel(
    baseURL: URL(string: "https://api.openai.com/v1")!,
    modelID: "gpt-4.1",
    authentication: .apiKey(apiKey) // Sends `Authorization: Bearer <key>`
)

let session = LanguageModelSession(model: model)
for try await snapshot in session.streamResponse(to: Prompt("Write a haiku about Swift.")) {
    print(snapshot.content)
}
```

Highlights:
- Collision-safe parallel tool call assembly, streaming `<think>...</think>` extraction when structured reasoning fields are absent, and multi-dialect reasoning replay.
- Package default `CompatibilityPolicy.strict`, with opt-in `.adaptive` mode and read-only `CompatibilityEventObserver` for third-party OpenAI-compatible gateways.

### 3. OpenAI Responses (`OpenAIResponsesModel`)

```swift
import Foundation
import FoundationModels
import RemoteFoundationModels

let model = OpenAIResponsesModel(
    baseURL: URL(string: "https://api.openai.com/v1")!,
    modelID: "gpt-5",
    authentication: .apiKey(apiKey)
)

let session = LanguageModelSession(model: model)
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

Highlights:
- Stateless by default (`ServerStoragePolicy.notStored` -> `"store": false`, never sending `previous_response_id` or `conversation`), requesting `include: ["reasoning.encrypted_content"]` for stateless reasoning continuity.
- Suppresses intermediate `commentary` phase messages during `@Generable` guided generation.

## Authentication (`RemoteAuthentication`) & Keyless Configurations

Every protocol's `Executor.Configuration` is a pure `Hashable & Sendable` value containing **zero secrets and zero closures**. Credentials, transport, and telemetry hooks live on the `Model`:

```swift
// Static API key (mapped automatically to `Authorization: Bearer` or `x-goog-api-key`)
RemoteAuthentication.apiKey("...")

// Lazy async Keychain / secret store lookup per request
RemoteAuthentication.apiKeyProvider {
    try await secretStore.loadAPIKey()
}

// Custom single header (e.g. Azure `api-key`)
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

## Transport (`HTTPTransport`), Redirection Security & Observation

All models and `ModelDiscoveryClient` accept any `HTTPTransport: Sendable` (defaulting to `URLSessionHTTPTransport.shared`):

- **Ephemeral session pooling & customization**: Pooled by timeout bucket with `URLSessionConfiguration.ephemeral`, `urlCache = nil`, and disabled cookie/credential persistence by default. Supply `URLSessionHTTPTransport.Configuration(configureSession:authenticationChallengeHandler:)` to customize proxies, `waitsForConnectivity`, TLS/mTLS pinning, or caching without re-implementing `HTTPTransport`.
- **Configurable 30x redirect guard**: Defaults to `.sameOrigin` (restores stripped `Authorization`, `x-goog-api-key`, and custom authentication headers across same-origin redirects; refuses cross-origin redirects with `RemoteModelError.redirectRefused`). Opt into `.followCrossOriginStrippingCredentials`, `.refuseAll`, `.custom` redirect decisions, and custom `maxRedirects` via `URLSessionHTTPTransport.Configuration`.
- **Frame-level SSE idle watchdog**: Uses `ContinuousClock` and resets only on real SSE frames (ignoring `: keep-alive` comments) to detect stalled streams promptly.
- **Bounded error body reads**: Caps error response body reads (`maxErrorBodyBytes`, default `65_536`) and immediately cancels the underlying streaming task.
- **Sanitized outbound observation**: Supply `OutboundRequestObserver` to inspect normalized URL, method, `hasImageAttachments`, and request body while unconditionally stripping authentication headers.

## Native Image Attachments & `ImageEncoding`

Pass images using standard `FoundationModels` `Transcript.AttachmentSegment` (`Attachment(cgImage)` / `Attachment(imageURL:)` on OS 27.0+, or `DataAttachmentRepresentable` on OS 27.2+):

```swift
let prompt = Prompt {
    "Extract line items from this receipt."
    Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

`ImageEncoding` uses `CoreGraphics` and `ImageIO` (zero UIKit/AppKit) backed by a memory-pressure-aware LRU cache. By default (`ImageEncoding.default`), it downscales to `maxLongEdge: 2048`, bakes `CGImagePropertyOrientation` upright, flattens transparency onto opaque sRGB white, strips 100% of EXIF/GPS/TIFF metadata, and encodes JPEG at `quality: 0.85`. Advanced policies are configurable directly on model options:

- **Lossless PNG & custom backgrounds**: `ImageEncoding.losslessPNG` (`.png()` preserving alpha), `.png(backgroundColor: .black)`, or `.jpeg(quality: 0.9, backgroundColor: .black)`.
- **Unscaled full resolution**: Pass `maxLongEdge: nil` to disable downscaling while still orienting pixels upright.
- **Metadata retention**: Defaults to `.stripAll`; opt into `.preserveExcludingLocation` (retains EXIF/TIFF/IPTC while stripping GPS) or `.preserveAll` (retains all metadata, normalizing orientation to `.up` to prevent double-rotation).
- **Raw-byte passthrough**: `ImageEncoding.passthrough(allowedFormats:fallback:)` forwards raw JPEG/PNG/WebP bytes untouched (bypassing re-encoding, resizing, and metadata stripping) and falls back to normalization for `CGImage` inputs or non-matching container formats.

- OpenAI protocols serialize attachments as `data:<mimeType>;base64,...` URIs.
- `GeminiInteractionsModel` serializes attachments as native inline blocks: `{"type": "image", "data": "<raw-base64>", "mime_type": "<mimeType>", "resolution": ...}` (raw Base64 with no `data:` prefix).

## Model Discovery (`ModelDiscoveryClient`)

`ModelDiscoveryClient` is stateless and vendor-agnostic, supporting both OpenAI-compatible `GET .../models` (smart version normalization, lenient envelopes, cursor pagination) and Google Gemini native `GET .../{version}/models?pageSize=1000` (`x-goog-api-key`, `nextPageToken`, `models/` prefix stripping), plus custom endpoint escape hatches:

```swift
let client = ModelDiscoveryClient()

let geminiModels = try await client.listModels(
    baseURL: GeminiInteractionsModel.defaultBaseURL,
    protocol: .geminiNative(apiVersion: "v1beta"),
    authentication: .apiKey(geminiKey)
)

let openAIModels = try await client.listModels(
    baseURL: URL(string: "https://api.openai.com")!,
    protocol: .openAICompatible,
    authentication: .apiKey(openAIKey)
)
```

Every `DiscoveredModel` uses **tri-state `Bool?` capability flags** (`supportsVision`, `supportsToolCalling`, `supportsStructuredOutput`, `supportsReasoning`) so missing provider metadata stays `nil` rather than fabricating `false`, alongside `rawMetadata: JSONObject?` for downstream enrichment.

## Dual-Layer Error Model

1. **Apple `FoundationModels` errors**:
   - `LanguageModelError.rateLimited` (honoring `Retry-After`, `retry-after-ms`, and `google.rpc.RetryInfo`)
   - `LanguageModelError.timeout`
   - `LanguageModelError.contextSizeExceeded`
   - `LanguageModelError.guardrailViolation` / `.refusal`
   - `LanguageModelError.unsupportedCapability` / `.unsupportedTranscriptContent` / `.unsupportedGenerationGuide`
   - `GeneratedContent.ParsingError` (JSON parse failures, `@Guide` violations, truncated structured output)
   - `CancellationError` (strictly propagated and never retried)
2. **Structured `RemoteModelError`** (English developer diagnostics with `statusCode`, `providerCode`, `retryAfter`, `isRetryable`, `isQuotaExhausted`):
   - `missingCredentials`
   - `unauthorized` (HTTP 401 and Google RPC `API_KEY_INVALID` / `API_KEY_EXPIRED`)
   - `forbidden` (HTTP 403 / `permission_denied`)
   - `quotaExceeded` (HTTP 402, `insufficient_quota`, `RESOURCE_EXHAUSTED`, spend limits — **always classified before HTTP 429** so depleted accounts are never retried as transient throttling)
   - `incompatibleEndpoint` (404 / 405 / 501 / `model_not_found`)
   - `streamInterrupted` (premature EOF before terminal stream event)
   - `redirectRefused` (HTTP 30x redirect refused by transport policy)
   - `authenticationChallengeCancelled` (transport authentication challenge cancelled by handler)
   - `networkUnavailable`, `serverError` (5xx), `httpError`

`RetryPolicy` (default `maxRetries: 2`) applies only **before the first visible channel event**; once streaming output begins, errors propagate immediately without retrying.

## Architecture

`RemoteFoundationModels` is a single library target organized into four focused directories of deep modules (guarded by `./scripts/check.sh`):

- **`Shared/` (`Sources/RemoteFoundationModels/Shared/`)**: `HTTPTransport` & ephemeral `URLSessionHTTPTransport` byte transport with redirect guard, `RemoteHTTPClient` (sanitized observation, pre-first-byte retries, frame-level SSE parsing & idle watchdog, multi-dialect HTTP/embedded error decoding), `EndpointURLResolver` (5-endpoint URL normalization & canonical origin derivation), insertion-ordered `JSONValue` / `JSONObject`, `CoreGraphics`/`ImageIO` `ImageEncoding` + `EncodedImageCache`, `ModelDiscoveryClient`, and `RemoteModelError` (preserving the dual `WireErrorClassification` seam between `ModelDiscoveryClient` and `LanguageModelExecutor`).
- **`Bridge/` (`Sources/RemoteFoundationModels/Bridge/`)**: Three cross-protocol Apple `FoundationModels` deep modules — `BridgedGenerationRequest` (single-pass tool pairing, prior-turn reasoning pruning, option normalization, multimodal attachment encoding), `PreparedGenerationSchema` / `PreparedTurnSchemas` (single-pass schema encoding, strict/portable normalization, client-side `@Guide` validation, three-state HTTP 400 rejection classification), and `GenerationChannelSink` (automatic output-commit tracking and unified token-usage routing).
- **`OpenAI/` (`Sources/RemoteFoundationModels/OpenAI/`)**: `OpenAIChatCompletionsModel`, `OpenAIResponsesModel`, `OpenAITurnDriver` (unified L1/L2/L3 adaptive loop behind `OpenAIProtocolDialect`), `OpenAICompatibilityPolicy`, and protocol SSE accumulators (`OpenAIChatWire`, `OpenAIResponsesWire`).
- **`Gemini/` (`Sources/RemoteFoundationModels/Gemini/`)**: `GeminiInteractionsModel`, `GeminiInteractionsOptions`, `GeminiTranscriptEncoder`, `GeminiStreamTranslator`, and `GeminiInteractionsWireTypes`.

> **Migration from `0.1.0`**:
> - **Merged `RemoteFoundationModelsWire` target**: Replace any `import RemoteFoundationModelsWire` statements and module-qualified type names (for example `RemoteFoundationModelsWire.JSONValue`) with `RemoteFoundationModels`, and update `NSError` domain checks for moved error types (`RemoteModelError`, `ImageEncodingError`, `JSONParsingError`) from `RemoteFoundationModelsWire.*` to `RemoteFoundationModels.*`.
> - **Removed `HTTPRequest.sseIdleTimeout`**: `URLSessionHTTPTransport` is now a pure byte transport; configure SSE idle timeouts on the model options (`OpenAIChatCompletionsOptions.sseIdleTimeout`, `OpenAIResponsesOptions.sseIdleTimeout`, `GeminiInteractionsOptions.sseIdleTimeout`) instead of `HTTPRequest`.
> - **Unified OpenAI canonical origin format**: OpenAI persisted `rfm.origin` transcript metadata now hashes the resolved endpoint URL (matching Gemini); pre-existing `0.1.0` OpenAI transcripts with raw-`baseURL` origin tags fail closed and drop legacy replay metadata rather than replaying across mismatched origins.

## Testing & Verification

### Full Local Verification (Static Guardrails + Offline Tests + Release Build)

```bash
./scripts/check.sh
```

### Offline Test Suite (Default)

```bash
swift test
```

All wire tests, `NWListener` localhost loopback transport tests, and `LanguageModelSession` bridge tests run 100% offline with zero network calls. Live tests under `Tests/RemoteFoundationModelsTests/Live/` are tagged with `@Tag(.liveNetwork)` and gated with `.enabled(if:)`, skipping in 0 ms by default.

### Running Gated Live Smoke Tests

Enable live tests explicitly with `RFM_LIVE_TESTS=1` and the relevant provider API key(s):

```bash
# Google Gemini Interactions + native listModels + image attachment
RFM_LIVE_TESTS=1 \
RFM_LIVE_GEMINI_API_KEY="AIza..." \
RFM_LIVE_GEMINI_MODEL="gemini-2.5-flash" \
swift test --filter GeminiLiveSmokeTests

# OpenAI Chat Completions & Responses + listModels + image attachment
RFM_LIVE_TESTS=1 \
RFM_LIVE_OPENAI_API_KEY="sk-..." \
swift test --filter OpenAILiveSmokeTests
```

Optional overrides:
- `RFM_LIVE_GEMINI_BASE_URL` / `RFM_LIVE_GEMINI_MODEL`
- `RFM_LIVE_OPENAI_BASE_URL` / `RFM_LIVE_OPENAI_MODEL`

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for architecture invariants and verification guidelines.

## License

Copyright 2026 Jian Gao. Licensed under the [Apache License, Version 2.0](LICENSE).
