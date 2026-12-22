# RemoteFoundationModels

[![CI](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml/badge.svg)](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![DocC Documentation](https://img.shields.io/badge/DocC-Documentation-blue)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
[![Latest Release](https://img.shields.io/github/v/release/gaojian1123/RemoteFoundationModels)](https://github.com/gaojian1123/RemoteFoundationModels/releases)
[![License](https://img.shields.io/github/license/gaojian1123/RemoteFoundationModels)](LICENSE)

English | [简体中文](README.zh-CN.md)

Drop-in Apple OS 27 `FoundationModels` (`LanguageModel` & `LanguageModelExecutor`) adapters for remote OpenAI, Google Gemini, and OpenAI-compatible inference servers.

Plug any supported remote model straight into `LanguageModelSession` using `Prompt`, `@Generable`, `Tool`, streaming, reasoning, and native images—with zero external package dependencies and zero `UIKit` / `AppKit` imports. On OS 27.2+, opt into text files, PDFs, and supported Office and OpenDocument files.

## Highlights

- **Native `FoundationModels` ergonomics**: Single-module `import RemoteFoundationModels` exposes all adapters, model discovery, image encoding, and transport types under Swift 6 strict concurrency.
- **Cross-platform Apple OS 27.0+**: Runs identically across iOS, macOS, visionOS, and watchOS using `CoreGraphics` and `ImageIO` (no `UIKit` / `AppKit`).
- **Privacy-first transport**: Built-in transports use ephemeral sessions without cookies or disk cache and refuse cross-origin redirects. Images are stripped of EXIF/GPS metadata. Responses and Gemini Interactions always request `store: false`.
- **Structured output & tool calling**: Configure OpenAI output and tool constraints independently. Gemini uses its native schema rules. All adapters validate answers and tool arguments against the original `@Guide` constraints.
- **Typed endpoints**: `RemoteEndpoint<API>` shares authentication, headers, transport and discovery within a protocol family. Swift rejects mismatched model and endpoint types.

## Choosing a Protocol

| Model | Endpoint | Default Auth Header | Best For |
| --- | --- | --- | --- |
| `OpenAIResponsesModel` | `POST .../responses` | `Authorization: Bearer` | OpenAI reasoning models and Responses-compatible gateways |
| `OpenAIChatCompletionsModel` | `POST .../chat/completions` | `Authorization: Bearer` | OpenAI-compatible gateways & local servers (OpenRouter, Azure, Ollama, vLLM, LM Studio) |
| `GeminiInteractionsModel` | `POST .../{version}/interactions` | `x-goog-api-key` | Google Gemini models via the native Interactions API |

## Requirements

- Swift 6.4+
- Xcode 27.2+
- iOS 27.0+ · macOS 27.0+ · visionOS 27.0+ · watchOS 27.0+

## Installation

The examples on `main` may use unreleased APIs. If you install a [release](https://github.com/gaojian1123/RemoteFoundationModels/releases), select its tag on GitHub and follow the README at that tag.

### Swift Package Manager (`Package.swift`)

To try the examples on `main`:

```swift
dependencies: [
  .package(
    url: "https://github.com/gaojian1123/RemoteFoundationModels.git",
    branch: "main"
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
> For a release, replace `branch: "main"` with `.upToNextMinor(from: "<release-tag>")` using your chosen version. Before `1.0`, minor releases may break source compatibility; patch releases remain compatible.

### Xcode

Open **File → Add Package Dependencies...** and enter:

```text
https://github.com/gaojian1123/RemoteFoundationModels.git
```

Choose **Branch** (`main`) for the development examples or **Up to Next Minor Version** starting at your chosen release.

## Quick Start

Every adapter conforms to `FoundationModels.LanguageModel`. Supply a model ID available to your account and pass `.openAI(...)` or `.gemini(...)` directly to `endpoint:`. Omit `baseURL` to use the official endpoint without `try`. Swift infers the endpoint type from the model; use `OpenAIEndpoint` or `GeminiEndpoint` when spelling out the type. Discovery is optional.

### OpenAI Responses (`OpenAIResponsesModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let model = OpenAIResponsesModel(
  id: "gpt-6.2-sol",
  endpoint: .openAI(authentication: .apiKey(apiKey))
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

### OpenAI Chat Completions (`OpenAIChatCompletionsModel`)

```swift
import FoundationModels
import RemoteFoundationModels

let model = OpenAIChatCompletionsModel(
  id: "gpt-6-luna",
  endpoint: .openAI(authentication: .apiKey(apiKey))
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
  id: "gemini-3.5-flash-lite",
  endpoint: .gemini(authentication: .apiKey(geminiKey))
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(
  to: Prompt("Explain structured concurrency in one paragraph."),
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

For protocol-specific details, see [gateway and Gemini options](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md), [tool calls and reasoning replay](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md), and [token usage](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#usage-and-privacy).

## Usage Guides

### Endpoints and model options

Choose the factory by protocol, not provider. Use `try` when passing a custom HTTP(S) `baseURL`. For `.openAI`, supply the full API prefix, including any required version. For `.gemini`, supply the service root or proxy prefix and select `apiVersion` separately. See [URL examples](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md#supply-an-opaque-path-prefix).

All three adapters take `support` and `options` separately. Use `support` to describe the model's capabilities and accepted input types. Use `options.execution` for timeouts and retries, and `options.attachments` to control which attachments the app may send, their encoding, and size limits. Models using the same adapter can share `Options` even when their capabilities differ.

Chat Completions and Responses share `OpenAIStructuredOutput` through `structuredOutput` and `OpenAIToolOptions` through `tools`.

`ModelSupport` defaults to `.vision`, `.guidedGeneration`, `.reasoning`, and `.toolCalling`. Setting `capabilities` replaces that set. The read-only `model.capabilities` reflects the attachment policy as well.

This example omits reasoning, limits data attachments to PNG and PDF, and allows up to 20 MiB of PDFs per request:

```swift
import UniformTypeIdentifiers

let support = ModelSupport(
  capabilities: [.vision, .guidedGeneration, .toolCalling],
  dataAttachmentTypes: [.png, .pdf]
)
let execution = ExecutionPolicy(requestTimeout: .seconds(90), retryPolicy: .disabled)
let attachments = AttachmentPolicy(image: .losslessPNG, pdf: .init(maxTotalBytes: 20 * 1024 * 1024))
let options = OpenAIResponsesModel.Options(execution: execution, attachments: attachments)
let model = OpenAIResponsesModel(id: modelID, endpoint: endpoint, support: support, options: options)
```

On OS 27.2+, `support.dataAttachmentTypes` matches the original `UTType` **exactly**: `.image` doesn't include `.png`. `nil` adds no filter; `[]` rejects all data attachments, including those created with `Attachment(fileURL:)`. This filter doesn't affect native `Attachment(cgImage)` or `Attachment(imageURL:)`. Listing a type never enables a disabled category or adds support to a protocol.

Both OpenAI adapters reject top-K sampling (`.random(top:seed:)`) and accept top-P. Only Chat accepts a seed, which must fit in `Int64`. Gemini Interactions rejects explicit `temperature` and `samplingMode`. Unsupported combinations throw `RemoteModelError.incompatibleEndpoint` before authentication.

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

**OpenAI-compatible endpoints** use `OpenAIJSONSchemaOptions` for both `.jsonSchema()` answers and function parameters. Each defaults to `strict: true` and `constraintEncoding: .keywords`. Only strict schemas require optional fields to appear with a value or `null`. Use `.jsonSchema(.init(strict: false))` for a best-effort answer schema, or `.jsonObject` to put the schema with its constraint keywords in the prompt instead. Neither changes tools.

Request scalars and arrays directly with `generating: Double.self` or `generating: [String].self`. By default, both OpenAI adapters [wrap strict scalar and array answers](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md#scalar-and-array-answers) in a single `value` field on the wire. Swift and conversation history see only the inner value. For gateways that accept bare roots, use `structuredOutput: .jsonSchema(wrapsNonObjectRoots: false)`.

For a server that needs bounds expressed as `description` hints, reuse one preset. Each destination gets its own copy, so changing `options.tools.schema.strict` only affects function parameters:

```swift
let schema = OpenAIJSONSchemaOptions(constraintEncoding: .descriptionHints)
var options = OpenAIResponsesModel.Options(
  structuredOutput: .jsonSchema(schema),
  tools: .init(schema: schema)
)
options.tools.schema.strict = false
```

**Gemini Interactions** preserves optional fields, numeric bounds, and array counts automatically. It expresses constraints such as regular expressions as description hints.

All adapters [check required fields, types, and the original `@Guide` constraints](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md#client-side-guide-validation) for structured answers and tool arguments. `@Generable` ignores extra fields even when the server was asked for strict output. They remain in `rawContent`, transcripts, and replay.

Unsupported schema shapes detected before dispatch throw `LanguageModelError.unsupportedGenerationGuide`; invalid answers and arguments throw `GeneratedContent.ParsingError`. No adapter retries HTTP 400 with a different schema.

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

### Images and opt-in file attachments

Pass `attachments: .disabled` to disable all attachments. Images require both `.vision` in `support.capabilities` and a non-`nil` `options.attachments.image`. Setting `image: nil` removes `.vision` from `model.capabilities` without affecting other capabilities. The adapters reject disallowed images in prompts, paired tool results, and replayed history, including Responses messages and Gemini thought summaries.

Use the standard `FoundationModels` initializers `Attachment(cgImage)` or `Attachment(imageURL:)`. On OS 27.2+, you can also pass encoded bytes using `Attachment(data: imageData, contentType: .png)`:

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

`ImageEncoding` uses `CoreGraphics` and `ImageIO` with a memory-pressure-aware LRU cache. It bakes orientation upright, strips EXIF, GPS, TIFF and IPTC metadata, and disables embedded thumbnails. By default, it limits the long edge to 2048 pixels, flattens transparency onto white and encodes sRGB JPEG at quality 0.85. Set `attachments.image` to `.losslessPNG` to retain alpha or use `ImageEncoding(format: .png, maxLongEdge: nil)` to also disable downscaling. Gemini's `imageResolution` controls server-side image tokenization, not the local encoder.

#### Text and documents (OS 27.2+)

Use `Attachment(data:contentType:)` for in-memory bytes or `try Attachment(fileURL:)` for a local file. Enable each category separately; none requires `.vision`.

- `text`: All three adapters send UTF-8 plain text, Markdown, JSON, delimited text (including CSV and TSV), and recognized source code as text parts, preserving whitespace and order.
- `document`: Responses and Gemini Interactions accept DOC, DOCX, XLS, XLSX, PPT, PPTX, and ODT. Gemini also accepts DOTX, ODS, and ODP. Chat Completions rejects these documents locally.
- `pdf`: All three adapters accept PDFs when explicitly enabled, independently of `document`.

```swift
import UniformTypeIdentifiers

let files = AttachmentPolicy(image: nil, text: .init(maxTotalBytes: 64 * 1024), document: .default)
let model = OpenAIResponsesModel(id: modelID, endpoint: endpoint, options: .init(attachments: files))
let response = try await LanguageModelSession(model: model).respond {
  "Compare the notes with the report."
  Attachment(data: notesData, contentType: .plainText).label("Notes")
  try Attachment(fileURL: reportURL).label("Report")
}
```

`reportURL` points to a local file such as `report.docx`. The initializer infers its type and reads its bytes synchronously, including for security-scoped URLs. It doesn't send the path or original filename. Read large files off the main actor; the model's size limits apply at dispatch, not during the read.

Files are restricted to user prompts. `pdf`, `text`, and `document` each use `FileAttachmentOptions` with a separate `maxTotalBytes` budget (10 MiB by default), including retained history. Text must be nonempty UTF-8 without NULs. Documents are sent intact, including metadata. The adapter checks the file type and container header, not the full document or remote model support. See [file validation and wire formats](Sources/RemoteFoundationModels/Documentation.docc/ImageAndFileAttachments.md).

#### Opt-In Inline PDF Attachments (OS 27.2+)

Inline PDF prompt attachments (`Attachment(data: pdfData, contentType: .pdf)`) are **disabled by default** (`attachments.pdf == nil`) and independent of `.vision`. Only enable them if the remote model accepts PDFs. Use `AttachmentPolicy(pdf: .default)` to keep image encoding enabled, or allow PDFs alone:

```swift
let pdfModel = OpenAIResponsesModel(
  id: "gpt-6.2-sol",
  endpoint: .openAI(authentication: .apiKey(apiKey)),
  options: .init(attachments: .init(image: nil, pdf: .default)) // 10 MiB aggregate raw byte limit
)
```

Key validation and privacy characteristics:
- **Validation before dispatch**: Accepted only in user `.prompt` entries (rejected in system instructions and paired `.toolOutput` entries). Each PDF must be non-empty and begin with the 5-byte `%PDF-` header, and the aggregate raw size of all retained PDFs in the request must not exceed `maxTotalBytes` (default `10 * 1024 * 1024`, checked before Base64 encoding; exact limit allowed). Violations throw `LanguageModelError.unsupportedTranscriptContent` before any HTTP request is sent.
- **Inline Base64 wire encoding**: Serialized inline as `input_file` (`OpenAIResponsesModel`), `file` (`OpenAIChatCompletionsModel`), or `document` with raw Base64 (`GeminiInteractionsModel`)—no Files API uploads or remote PDF URLs.
- **Privacy caveats**: Unlike `ImageEncoding`, original PDF bytes are sent verbatim without stripping PDF document metadata or embedded objects. PDFs kept in a `LanguageModelSession`'s transcript history are replayed inline on subsequent turns within that session and continue counting toward `maxTotalBytes`.

### Third-Party & Local OpenAI-Compatible Endpoints

Configure only the differences your server needs. For example, this endpoint emits tagged reasoning, needs hints for output constraints, and accepts non-strict tools:

```swift
import Foundation
import RemoteFoundationModels

let local = try RemoteEndpoint.openAI(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none)
let localModel = OpenAIChatCompletionsModel(
  id: "qwen3:8b",
  endpoint: local,
  options: .init(
    structuredOutput: .jsonSchema(.init(constraintEncoding: .descriptionHints)),
    tools: .init(schema: .init(strict: false)),
    compatibility: .init(extractsTaggedReasoning: true)
  )
)
```

#### Stateless Responses Gateways (OpenRouter, Ollama, vLLM)

`OpenAIResponsesModel` always sends `store: false`, never sends `previous_response_id` or `conversation`, and preserves returned item IDs separately from tool `call_id`. If the same local server supports Responses, reuse its endpoint:

```swift
let gatewayResponses = OpenAIResponsesModel(
  id: "qwen3:8b", endpoint: local, options: .init(tools: .init(schema: .init(strict: false)))
)
```

The [Responses gateway smoke test](CONTRIBUTING.md#live-smoke-tests) checks a single prompt. Verify multi-turn reasoning and tool replay separately on your gateway.

### Model Discovery

List an OpenAI-compatible or native Gemini catalog using the same endpoint as inference. Each lookup has its own request timeout, retry policy, and page limit (20 by default).

```swift
let openAI = RemoteEndpoint.openAI(authentication: .apiKey(openAIKey))
let openAIModels = try await openAI.listModels()

let gemini = RemoteEndpoint.gemini(apiVersion: .v1beta, authentication: .apiKey(geminiKey))
let geminiModels = try await gemini.listModels(maxPages: 5)
```

Use `DiscoveredModel.id`, not the display name, to select a model. OpenAI-compatible IDs retain any `models/` prefix; only native Gemini resource names drop it. Results include optional display name, owner, context and output limits, and **tri-state `Bool?` capabilities** (`supportsVision`, `supportsToolCalling`, `supportsStructuredOutput`, `supportsReasoning`). Missing information stays `nil`. Discovery never sets the model's `support` automatically. Apps with their own catalog can supply identifiers directly.

## Authentication, Privacy & Observability

### Authentication (`RemoteAuthentication`) & Keyless Configurations

`RemoteEndpoint` holds credentials, nonsecret `extraHeaders`, and a transport. Each model's nested `Options` describes inference behavior, not a persisted settings format. Its `Executor.Configuration` is an opaque `Hashable & Sendable` value with **no credentials, request headers, or closures**. URL user information, query, and fragment stay out of executor identity. Direct executor calls reject a model from another HTTP origin before resolving credentials.

See [authentication examples](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#authentication) for static keys, rotating tokens, custom headers, and local servers without authentication.

`.apiKey(provider:)` and `.headers(provider:)` resolve credentials once per catalog lookup or inference turn. Pagination, retries, and Gemini continuation hops reuse those credentials. The next lookup or turn calls the provider again.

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
  id: "gpt-6.2-sol",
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

Implement `HTTPTransport.send(_:)` to [add tracing or use a custom network stack](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#custom-transport).

`HTTPResponse` supplies asynchronous byte chunks and cancellation. The library collects discovery pages, parses inference streams, and reads at most 64 KiB of an HTTP error body. The SSE idle timeout (`execution.sseIdleTimeout`, 60 seconds by default) resets only on actual events, not `: keep-alive` comments.

### Privacy & Security by Default

- **Built-in transports**: Ephemeral sessions disable caching, cookies, and credential storage. Same-origin redirects preserve authentication; cross-origin redirects fail with `RemoteModelError.redirectRefused`. Replacement network stacks must enforce their own redirect and privacy policies.
- **Image and file privacy**: `ImageEncoding` strips EXIF, GPS, TIFF, and IPTC metadata and disables embedded thumbnails. Opt-in documents and PDFs retain original metadata and embedded objects. Text files become prompt text.
- **Stateless requests**: OpenAI Responses and Gemini Interactions send `"store": false`. This is separate from Gemini's implicit prefix caching.
- **Replay metadata**: Responses citations and Gemini summary links omit URL credentials, queries and fragments. If redaction would change a signed Gemini thought, the adapter rejects the response rather than storing the private URL or rewriting signed content. This doesn't sanitize generated text.

To report a security issue privately, see [SECURITY.md](SECURITY.md).

## Error Handling & Retries

Inference adapters map remote failures to the errors below. Model discovery reports `RemoteModelError`, underlying transport errors such as `URLError`, or `CancellationError` directly. Both operations propagate errors thrown by credential providers unchanged.

| Layer | Error Types | Notes |
| --- | --- | --- |
| **Apple `FoundationModels`** | `LanguageModelError.rateLimited`, `.timeout`, `.contextSizeExceeded`, `.guardrailViolation`, `.refusal`, `.unsupportedCapability`, `.unsupportedTranscriptContent`, `.unsupportedGenerationGuide`, `GeneratedContent.ParsingError`, `CancellationError` | Honors `Retry-After`, `retry-after-ms`, `google.rpc.RetryInfo`, and `x-should-retry`; `CancellationError` is strictly propagated and never retried. |
| **Structured `RemoteModelError`** | `missingCredentials`, `unauthorized`, `forbidden`, `quotaExceeded`, `incompatibleEndpoint`, `streamInterrupted`, `redirectRefused`, `authenticationChallengeCancelled`, `networkUnavailable`, `serverError`, `httpError` | Exposes `statusCode`, `providerCode`, `retryAfter`, `isRetryable`, and `isQuotaExhausted`. |

Key reliability guarantees:
- **Quota before throttling**: Depleted accounts (HTTP 402, `insufficient_quota`, spend limits) fail immediately with `RemoteModelError.quotaExceeded`. A temporary rate limit can be retryable even when both cases use HTTP 429. See [quota classification](Sources/RemoteFoundationModels/Documentation.docc/ErrorHandlingAndRetries.md#quota-exhaustion-precedence).
- **Pre-commit retries only**: `RetryPolicy` (default `maxRetries: 2` with exponential backoff, jitter, and `longestServerWait: .seconds(30)`) applies **only before the committed output barrier** (the first caller-visible text, reasoning, or tool-call event); once output begins, errors propagate immediately without retrying.

## Documentation & Contributing

- **API Reference (DocC)**: [Swift Package Index Documentation](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
- **Verification**: [Local checks](CONTRIBUTING.md#verification) use no external services by default. [Live smoke tests](CONTRIBUTING.md#live-smoke-tests) are opt-in.
- **Architecture & Invariants**: [CONTRIBUTING.md](CONTRIBUTING.md) and [Architecture Decision Records](docs/adr/)
- **Domain Glossary**: [GLOSSARY.md](GLOSSARY.md)
- **Security Policy**: [SECURITY.md](SECURITY.md)
- **Code of Conduct**: [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)

## License

Copyright 2026 Jian Gao. Licensed under the [Apache License, Version 2.0](LICENSE).
