# Error Handling, Retries, and Streaming Reliability

Understand the two-layer error taxonomy, quota-before-throttling precedence, pre-commit retry boundaries, frame-level SSE idle watchdogs, and Gemini continuation hops.

## Overview

Remote inference calls can fail due to semantic model limits, schema validation mismatches, exhausted account quotas, transient server errors, or dropped streams. `RemoteFoundationModels` classifies failures consistently across OpenAI Responses, OpenAI Chat Completions, and Google Gemini Interactions so callers can recover cleanly.

### Two-Layer Error Model for Inference Adapters

``OpenAIResponsesModel``, ``OpenAIChatCompletionsModel``, and ``GeminiInteractionsModel`` map failures into two complementary layers:

| Layer | Error Types | Typical Causes |
| --- | --- | --- |
| **Apple `FoundationModels` & Swift Concurrency** | `LanguageModelError.rateLimited`, `.timeout`, `.contextSizeExceeded`, `.guardrailViolation`, `.refusal`, `.unsupportedCapability`, `.unsupportedTranscriptContent`, `.unsupportedGenerationGuide`, `GeneratedContent.ParsingError`, `CancellationError` | HTTP 429 / throttling, timeouts, safety/content filters, model refusals, unsupported model capabilities, invalid attachments, unsupported schemas, `@Guide` violations, truncated structured output, task cancellation |
| **Structured ``RemoteModelError``** | ``RemoteModelError/missingCredentials(message:)``, ``RemoteModelError/unauthorized(statusCode:providerCode:message:)``, ``RemoteModelError/forbidden(statusCode:providerCode:message:)``, ``RemoteModelError/quotaExceeded(statusCode:providerCode:message:)``, ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)``, ``RemoteModelError/streamInterrupted(message:)``, ``RemoteModelError/redirectRefused(originalURL:redirectedURL:statusCode:)``, ``RemoteModelError/authenticationChallengeCancelled(authenticationMethod:host:)``, ``RemoteModelError/networkUnavailable(message:)``, ``RemoteModelError/serverError(statusCode:providerCode:retryAfter:message:)``, ``RemoteModelError/httpError(statusCode:providerCode:retryAfter:message:)`` | Missing/invalid credentials, billing or quota exhaustion, bad base URL / 404 / malformed response, premature mid-stream EOF or statusless stream error, refused redirects, cancelled TLS/auth challenges, connectivity loss, 5xx or unclassified HTTP errors |

If the adapter can't represent a schema, it throws `LanguageModelError.unsupportedGenerationGuide` before authentication or HTTP. A server's schema rejection isn't retried with a different schema.

Malformed tool argument JSON throws `RemoteModelError.incompatibleEndpoint` on Chat Completions and Responses, but `GeneratedContent.ParsingError` on Gemini Interactions. Missing required arguments, incorrect types, and `@Guide` violations throw `GeneratedContent.ParsingError` on all three adapters. Extra fields alone don't cause an error.

`FoundationModels` can reject a native prompt image with `LanguageModelError.unsupportedCapability` when `.vision` is absent. The executor also throws this error for active tools, an output schema, or an explicit reasoning effort that the configured model doesn't support. Disallowed attachments that reach the adapter, including images in tool results, throw `LanguageModelError.unsupportedTranscriptContent` before dispatch. Inference can also propagate an error thrown by a credential provider or an ``ImageEncodingError`` from preparing an allowed attachment.

Inspect ``RemoteModelError/statusCode``, ``RemoteModelError/providerCode``, ``RemoteModelError/retryAfter``, ``RemoteModelError/isRetryable``, and ``RemoteModelError/isQuotaExhausted`` for structured telemetry and user-facing recovery logic.

### Model Discovery Error Contract

The official endpoint factories don't throw. When you pass `baseURL`, both factories validate the HTTP(S) address but don't check whether the server supports the path. Inspect the model's `endpointURL` to see the full request URL.

``RemoteEndpoint/listModels(requestTimeout:retryPolicy:maxPages:)`` does not translate failures to `LanguageModelError`. Instead it throws:

- the original error thrown by a credential provider,
- ``RemoteModelError`` (for example `.unauthorized`, `.quotaExceeded`, `.incompatibleEndpoint`, `.serverError`, or `.httpError`),
- the transport error (such as `URLError(.timedOut)` or a custom ``HTTPTransport`` error), or
- `CancellationError`.

When the transport throws a `URLError`, the client retains its error code and a redacted failing URL when available, not arbitrary diagnostic metadata. A refused redirect from a built-in transport carries only the sanitized source and destination URLs. The client removes private URL components and exact echoes of resolved authentication values (including the token without its `Bearer` prefix) from provider messages and error codes. An unparseable HTTP error body produces a status-based message instead of a snippet that may echo input. Treat diagnostics as sensitive: a provider can still quote parts of a prompt or credential.

### Quota Exhaustion Precedence

Many providers return HTTP 429 for both temporary rate limits and exhausted billing balances. `RemoteFoundationModels` **always classifies quota exhaustion before HTTP 429 rate limiting**:

- HTTP 402, `insufficient_quota`, `credit_balance_exhausted`, `billing_hard_limit_reached`, `*_spend_limit_exceeded`, and equivalent billing payloads map to ``RemoteModelError/quotaExceeded(statusCode:providerCode:message:)`` (``RemoteModelError/isQuotaExhausted`` is `true`, ``RemoteModelError/isRetryable`` is `false`).
- Google uses `RESOURCE_EXHAUSTED` for both cases. The adapter treats it as quota exhaustion unless `RATE_LIMIT_EXCEEDED` indicates temporary throttling. A separate depletion signal such as `insufficient_quota` still takes precedence.

### Pre-Commit Retries and the Committed Output Barrier

``RetryPolicy`` limits retries (`maxRetries: 2` by default) and server-requested delays (`longestServerWait: .seconds(30)` by default). The client manages exponential backoff and jitter:

- **Committed output barrier**: For streaming inference, retries are eligible **only before the first caller-visible text, reasoning, or tool-call output is emitted**. Receiving HTTP headers or SSE `: keep-alive` comments does not cross the barrier, so pre-commit transient failures can still retry; once visible output starts, any subsequent failure propagates immediately without duplicating partial output.
- **Server retry directives**: Backoff respects `Retry-After` (delta seconds or HTTP-date), `retry-after-ms`, and Google RPC `google.rpc.RetryInfo` (`retryDelay`). If the requested wait exceeds ``RetryPolicy/longestServerWait``, the adapter fails fast even if the error body is interrupted or the server asks for a retry. An explicit `x-should-retry: false` header disables retries; `x-should-retry: true` allows retrying an HTTP status error before commit (except `CancellationError` and `quotaExceeded`).
- **Strict cancellation**: `CancellationError` (and cancelled `URLError`s when `Task.isCancelled` is true) is never retried and always propagates promptly.

Set `options.execution.retryPolicy = .disabled` or pass `retryPolicy: .disabled` to `listModels` to turn off automatic retries. ``ExecutionPolicy/requestTimeout`` defaults to 120 seconds per inference request, not a deadline across retries or continuations. Discovery defaults to 30 seconds per request.

### Frame-Level SSE Idle Watchdog and Continuation Hops

- **SSE idle watchdog**: Across all three adapters and any ``HTTPTransport``, ``ExecutionPolicy/sseIdleTimeout`` defaults to 60 seconds. Set it to `nil` or a nonpositive duration to disable it. The timer resets only on a complete SSE event, not `: keep-alive` comments. Watchdog expiry raises `LanguageModelError.timeout`, while premature stream EOF raises ``RemoteModelError/streamInterrupted(message:)``.
- **Bounded error reads**: The client reads at most 64 KiB of a non-2xx response from any transport, then cancels the transfer. Built-in transports enforce this limit even when used directly.
- **Gemini continuation hops**: `interaction.completed` ends a hop without waiting for the connection to close. When ``GeminiInteractionsModel`` receives `requires_continuation` with a continuation token, ``GeminiInteractionsModel/Executor`` automatically issues follow-up stateless hops up to ``GeminiInteractionsModel/Options/maxContinuations`` (default `4`). The adapter accumulates partial JSON across hops. If continuation is still required after exhausting `maxContinuations`, structured-output requests notify ``TokenUsageObserver`` and throw `GeneratedContent.ParsingError`, while free-text turns keep any accumulated prose and usage without executing pending tools.
