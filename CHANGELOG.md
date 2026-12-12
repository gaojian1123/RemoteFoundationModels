# Changelog

All notable changes to `RemoteFoundationModels` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-12

### Added
- Initial standalone open-source release of `RemoteFoundationModels` (zero external dependencies, Swift 6.2 strict concurrency, iOS/macOS/visionOS/watchOS 27.0+ with OS 27.2 conditional gating).
- `OpenAIChatCompletionsModel` with streaming SSE text, collision-safe parallel tool calls, `<think>` extraction, multi-dialect reasoning replay, `@Generable` structured output, and opt-in `CompatibilityPolicy.adaptive`.
- `OpenAIResponsesModel` with stateless defaults (`store: false`), encrypted reasoning continuity, structured output commentary suppression, and native image attachments.
- `GeminiInteractionsModel` supporting the native Gemini Interactions `steps` SSE protocol, thought signature replay, `requires_continuation` loops, inclusive token usage mapping, and native inline image blocks.
- Stateless, vendor-agnostic `ModelDiscoveryClient` for OpenAI-compatible and Google Gemini native `listModels` endpoints with tri-state `Bool?` capabilities.
- Keyless `Hashable & Sendable` executor configurations paired with lazy `RemoteAuthentication`, ephemeral `URLSessionHTTPTransport` with same-origin redirect auth preservation / cross-origin refusal, sanitized `OutboundRequestObserver`, `ImageEncoding` (EXIF-stripping sRGB JPEG with LRU cache), and dual-layer Apple `FoundationModels` + `RemoteModelError` diagnostics.
- Deterministic offline wire, localhost loopback (`NWListener`), and `LanguageModelSession` test suites plus opt-in `RFM_LIVE_TESTS=1` live smoke tests.
