# Error Handling, Retries, and Streaming Reliability

Understand the two-layer error taxonomy, quota-before-throttling precedence, pre-commit retry boundaries, frame-level SSE idle watchdogs, and Gemini continuation hops.

## Overview

Remote inference calls can fail due to semantic model limits, schema validation mismatches, exhausted account quotas, transient server errors, or dropped streams. `RemoteFoundationModels` classifies failures consistently across OpenAI Responses, OpenAI Chat Completions, and Google Gemini Interactions so callers can recover cleanly.

### Two-Layer Error Model for Inference Adapters

``OpenAIResponsesModel``, ``OpenAIChatCompletionsModel``, and ``GeminiInteractionsModel`` map failures into two complementary layers:

| Layer | Error Types | Typical Causes |
| --- | --- | --- |
| **Apple `FoundationModels` & Swift Concurrency** | `LanguageModelError.rateLimited`, `.timeout`, `.contextSizeExceeded`, `.guardrailViolation`, `.refusal`, `.unsupportedTranscriptContent`, `GeneratedContent.ParsingError`, `CancellationError` | HTTP 429 / throttling, request, gateway, or SSE idle watchdog timeouts, context window overflow, safety/content filters, model refusals, invalid transcript/PDF attachments, `@Guide` or truncated structured-output/tool-argument JSON, task cancellation |
| **Structured ``RemoteModelError``** | ``RemoteModelError/missingCredentials(message:)``, ``RemoteModelError/unauthorized(statusCode:providerCode:message:)``, ``RemoteModelError/forbidden(statusCode:providerCode:message:)``, ``RemoteModelError/quotaExceeded(statusCode:providerCode:message:)``, ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)``, ``RemoteModelError/streamInterrupted(message:)``, ``RemoteModelError/redirectRefused(originalURL:redirectedURL:statusCode:)``, ``RemoteModelError/authenticationChallengeCancelled(authenticationMethod:host:)``, ``RemoteModelError/networkUnavailable(message:)``, ``RemoteModelError/serverError(statusCode:providerCode:retryAfter:message:)``, ``RemoteModelError/httpError(statusCode:providerCode:retryAfter:message:)`` | Missing/invalid credentials, billing or quota exhaustion, bad base URL / 404 / malformed response or tool JSON, premature mid-stream EOF or statusless stream error, refused redirects, cancelled TLS/auth challenges, connectivity loss, 5xx or unclassified HTTP errors |

Inspect ``RemoteModelError/statusCode``, ``RemoteModelError/providerCode``, ``RemoteModelError/retryAfter``, ``RemoteModelError/isRetryable``, and ``RemoteModelError/isQuotaExhausted`` for structured telemetry and user-facing recovery logic.

### `ModelDiscoveryClient` Error Contract

``ModelDiscoveryClient`` stays completely independent of `FoundationModels` and **never** throws `LanguageModelError`. Instead, `listModels` throws:

- ``RemoteModelError`` (for example `.unauthorized`, `.quotaExceeded`, `.incompatibleEndpoint`, `.serverError`, or `.httpError`),
- the underlying transport error (such as `URLError(.timedOut)` or a custom ``HTTPTransport`` error), or
- `CancellationError`.

### Quota Exhaustion Precedence

Many providers return HTTP 429 for both temporary rate limits and exhausted billing balances. `RemoteFoundationModels` **always classifies quota exhaustion before HTTP 429 rate limiting**:

- HTTP 402, `insufficient_quota`, `RESOURCE_EXHAUSTED`, `credit_balance_exhausted`, `billing_hard_limit_reached`, `*_spend_limit_exceeded`, and equivalent billing payloads map to ``RemoteModelError/quotaExceeded(statusCode:providerCode:message:)`` (``RemoteModelError/isQuotaExhausted`` is `true`, ``RemoteModelError/isRetryable`` is `false`).
- Depleted accounts therefore fail fast on the first attempt instead of burning retry budgets.

### Pre-Commit Retries and the Committed Output Barrier

``RetryPolicy`` (default: `maxRetries: 2`, `initialDelay: .milliseconds(500)`, `maxDelay: .seconds(8)`, `longestServerWait: .seconds(30)`, `jitterFactor: 0.25`) governs automatic transient retries:

- **Committed output barrier**: For streaming inference, retries are eligible **only before the first caller-visible text, reasoning, or tool-call output is emitted**. Receiving HTTP headers or SSE `: keep-alive` comments does not cross the barrier, so pre-commit transient failures can still retry; once visible output starts, any subsequent failure propagates immediately without duplicating partial output.
- **Server retry directives**: Backoff respects `Retry-After` (delta seconds or HTTP-date), `retry-after-ms`, and Google RPC `google.rpc.RetryInfo` (`retryDelay`). If the requested wait exceeds ``RetryPolicy/longestServerWait``, the adapter fails fast instead of stalling. An explicit `x-should-retry: false` header disables retries; `x-should-retry: true` allows retrying an HTTP status error before commit (except `CancellationError` and `quotaExceeded`).
- **Strict cancellation**: `CancellationError` (and cancelled `URLError`s when `Task.isCancelled` is true) is never retried and always propagates promptly.

Set ``RetryPolicy/disabled`` on model options or ``ModelDiscoveryClient`` to turn off automatic retries entirely.

### Frame-Level SSE Idle Watchdog and Continuation Hops

- **SSE idle watchdog**: Across all three streaming inference models and **any** ``HTTPTransport``, a `ContinuousClock` watchdog enforces `sseIdleTimeout` (default `60` seconds on ``OpenAIResponsesOptions``, ``OpenAIChatCompletionsOptions``, and ``GeminiInteractionsOptions``; set `nil` to disable the watchdog). The timer resets only when a complete SSE frame is dispatched—`: keep-alive` comments do not keep a stalled stream alive indefinitely. Watchdog expiry raises `LanguageModelError.timeout`, while premature stream EOF raises ``RemoteModelError/streamInterrupted(message:)``.
- **Bounded error reads**: Non-2xx HTTP error bodies are capped at ``HTTPTransport/maxErrorBodyBytes`` (default `65_536` bytes) across both buffered and streaming paths, canceling the underlying transfer immediately so large HTML error pages cannot exhaust memory.
- **Gemini continuation hops**: When ``GeminiInteractionsModel`` receives `requires_continuation` with a continuation token, ``GeminiInteractionsModel/Executor`` automatically issues follow-up stateless hops up to ``GeminiInteractionsOptions/maxContinuations`` (default `4`). If continuation is still required after exhausting `maxContinuations`, structured-output requests notify ``TokenUsageObserver`` and throw `GeneratedContent.ParsingError`, while free-text turns complete with accumulated output.
