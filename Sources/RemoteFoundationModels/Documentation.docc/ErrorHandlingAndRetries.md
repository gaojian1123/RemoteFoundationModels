# Error Handling, Retries, and Streaming Reliability

Understand the two-layer error taxonomy, quota-before-throttling precedence, pre-commit retry boundaries, frame-level SSE idle watchdogs, and Gemini continuation hops.

## Overview

Remote inference calls can fail due to semantic model limits, schema validation mismatches, exhausted account quotas, transient server errors, or dropped streams. `RemoteFoundationModels` classifies failures consistently across OpenAI Responses, OpenAI Chat Completions, and Google Gemini Interactions so callers can recover cleanly.

### Two-Layer Error Model for Inference Adapters

``OpenAIResponsesModel``, ``OpenAIChatCompletionsModel``, and ``GeminiInteractionsModel`` map failures into two complementary layers:

| Layer | Error Types | Typical Causes |
| --- | --- | --- |
| **Apple `FoundationModels` & Swift Concurrency** | `LanguageModelError.rateLimited`, `.timeout`, `.contextSizeExceeded`, `.guardrailViolation`, `.refusal`, `.unsupportedCapability`, `.unsupportedTranscriptContent`, `.unsupportedGenerationGuide`, `GeneratedContent.ParsingError`, `CancellationError` | HTTP 429 / throttling, timeouts, safety/content filters, model refusals, unsupported model capabilities, invalid attachments, unsupported schemas, malformed or invalid structured output and tool argument JSON, `@Guide` violations, task cancellation |
| **Structured ``RemoteModelError``** | ``RemoteModelError/invalidConfiguration(message:)``, ``RemoteModelError/invalidRequest(message:)``, ``RemoteModelError/unsupportedEnvironment(message:)``, ``RemoteModelError/missingCredentials(message:)``, ``RemoteModelError/unauthorized(statusCode:providerCode:message:)``, ``RemoteModelError/forbidden(statusCode:providerCode:message:)``, ``RemoteModelError/quotaExceeded(statusCode:providerCode:message:)``, ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)``, ``RemoteModelError/responseInterrupted(providerCode:message:)``, ``RemoteModelError/redirectRefused(originalURL:redirectedURL:statusCode:)``, ``RemoteModelError/authenticationChallengeCancelled(authenticationMethod:host:)``, ``RemoteModelError/networkUnavailable(message:)``, ``RemoteModelError/transportFailure(message:)``, ``RemoteModelError/serverError(statusCode:providerCode:retryAfter:message:)``, ``RemoteModelError/httpError(statusCode:providerCode:retryAfter:message:)`` | Invalid local endpoint/model/hosted-tool configuration, invalid or dialect-unsupported per-turn options or `TurnControls`, OS or build SDK < 27.2 inability to deliver generated media, missing/invalid credentials, billing or quota exhaustion, HTTP 404/405/410/415/501 or malformed unary/wire payloads, premature SSE EOF, aborted/resource-limited or empty/tool-incomplete/media-incomplete responses, or statusless mid-stream errors, refused redirects, cancelled TLS/auth challenges, transient connectivity loss, non-transient TLS/ATS/URL/transport failures, 5xx or unclassified HTTP errors |

If the adapter can't represent a schema, it throws `LanguageModelError.unsupportedGenerationGuide` before authentication or HTTP. A server's schema rejection isn't retried with a different schema.

Invalid static model or hosted-tool setup—such as a non-HTTP(S) `baseURL`, blank model ID or blank open wire string, `FunctionCallArguments.streaming` on a non-`v1beta` Gemini endpoint, `maxToolCalls < 1`, duplicate `hostedTools`, or invalid OpenAI or Gemini hosted-tool parameters—throws ``RemoteModelError/invalidConfiguration(message:)`` eagerly at endpoint or executor creation. Runtime configuration mismatches that depend on per-call inputs outside keyless `Executor.Configuration`—such as a mismatched model/executor origin or conflicting `extraHeaders`—also throw ``RemoteModelError/invalidConfiguration(message:)`` before network dispatch (during `listModels()` or `Executor.respond`). Invalid or dialect-unsupported per-turn controls—such as top-K sampling, unsupported sampling seeds, explicit Gemini `temperature`/`samplingMode`, corrupted or conflicting `TurnControls`, or structured output without a `.text` modality—throw ``RemoteModelError/invalidRequest(message:)`` before authentication. Delivering final generated media data entries on OS < 27.2 or builds compiled with an Xcode SDK earlier than 27.2 throws ``RemoteModelError/unsupportedEnvironment(message:)``.

Malformed or non-object tool argument JSON, disabled or unknown tool names, missing required arguments, incorrect types, and `@Guide` violations throw `GeneratedContent.ParsingError` on all three adapters. Extra fields alone don't cause an error. Structurally corrupted wire tool frames throw ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)``—for example, a missing or blank tool name on any adapter, a missing or blank `call_id` on OpenAI Responses (Chat Completions and Gemini synthesize missing or blank IDs), non-string argument fragments or final snapshots on OpenAI (or non-string `arguments_delta` fragments on Gemini, where `step.start` `arguments` may be a JSON object), or conflicting `done` arguments on OpenAI Responses.

`FoundationModels` can reject a native prompt image with `LanguageModelError.unsupportedCapability` when `.vision` is absent. The executor also throws this error for active tools, an output schema, or an explicit reasoning effort that the configured model doesn't support. Disallowed attachments that reach the adapter, including images in tool results, throw `LanguageModelError.unsupportedTranscriptContent` before dispatch. Encoding an allowed image can throw ``ImageEncodingError``. If a credential provider fails, inference throws ``RemoteModelError/missingCredentials(message:)`` unless cancelled.

Inspect ``RemoteModelError/statusCode``, ``RemoteModelError/providerCode``, ``RemoteModelError/retryAfter``, ``RemoteModelError/isRetryable``, and ``RemoteModelError/message`` (not log-safe; continue using `description` / `errorDescription` for content-free diagnostics) to decide how to recover. Transient connectivity `URLError`s map to retryable ``RemoteModelError/networkUnavailable(message:)``, while deterministic transport failures—TLS/certificate errors, App Transport Security blocks, invalid URLs, non-HTTP responses, and unknown app-defined ``HTTPTransport`` errors (without copying the app error's description)—map to non-retryable ``RemoteModelError/transportFailure(message:)``. Custom ``HTTPTransport`` implementations wishing to opt into pre-commit retries for transient socket failures can throw a transient `URLError` or ``RemoteModelError/networkUnavailable(message:)``.

### Model Discovery Error Contract

The official endpoint factories don't throw. When you pass `baseURL`, both factories validate the HTTP(S) address and throw ``RemoteModelError/invalidConfiguration(message:)`` for invalid URLs without checking whether the server supports the path. Inspect the model's `baseURL` and `endpointURL` to see the configured prefix and full request URL.

``RemoteEndpoint/listModels(requestTimeout:retryPolicy:maxPages:)`` does not translate failures to `LanguageModelError`. Instead it throws:

- the original error thrown by a credential provider,
- ``RemoteModelError`` (such as `.invalidConfiguration`, `.missingCredentials`, `.unauthorized`, `.forbidden`, `.quotaExceeded`, `.incompatibleEndpoint`, `.redirectRefused`, `.authenticationChallengeCancelled`, `.serverError`, or `.httpError`—including HTTP 408 as `.httpError` and HTTP 504 as `.serverError` with their `retryAfter` hints preserved),
- a `URLError` (including `URLError(.timedOut)` for transport or statusless timeouts) or the original app-defined ``HTTPTransport`` error, or
- `CancellationError`.

When the transport throws a `URLError`, the client retains its error code and a redacted failing URL when available, not arbitrary diagnostic metadata. A refused redirect from a built-in transport carries only the sanitized source and destination URLs.

### Diagnostic text and error data

The default `description` and `errorDescription` of ``RemoteModelError``, ``ImageEncodingError``, and ``DataEntryDecodingError`` report only the error category (and HTTP status or output MIME type when applicable). To inspect a specific failure, pattern-match its associated values. Provider messages and codes are **not log-safe**. The client removes private HTTP(S) URL components and exact echoes of resolved authentication values, but the provider can still quote prompts or other private content.

Validation diagnostics identify the declared field and violated rule or a JSON byte offset without quoting the value. `GeneratedContent.ParsingError.rawContent`, `unsupportedContent`, and a refusal's `explanation` are content, not diagnostic summaries. Your app decides whether to retain or disclose these fields and any errors thrown by its own credential providers or transports.

### Quota Exhaustion Precedence

Many providers return HTTP 429 for both temporary rate limits and exhausted billing balances. `RemoteFoundationModels` **always classifies quota exhaustion before HTTP 429 rate limiting**:

- HTTP 402, `insufficient_quota`, `credit_balance_exhausted`, `billing_hard_limit_reached`, `*_spend_limit_exceeded`, and equivalent billing payloads map to ``RemoteModelError/quotaExceeded(statusCode:providerCode:message:)`` (match `if case .quotaExceeded = error`; ``RemoteModelError/isRetryable`` is `false`).
- Google uses `RESOURCE_EXHAUSTED` for both cases. The adapter treats it as quota exhaustion unless `RATE_LIMIT_EXCEEDED` indicates temporary throttling. A separate depletion signal such as `insufficient_quota` still takes precedence.

### Pre-Commit Retries and the Committed Output Barrier

``RetryPolicy`` limits retries (`maxRetries: 2` by default) and server-requested delays (`longestServerWait: .seconds(30)` by default). The client manages exponential backoff and jitter:

- **Committed output barrier**: For streaming inference, retries are eligible **only before the first caller-visible text, reasoning, data output (including progressive image previews), or tool-call output is emitted**, and before a side-effect-capable hosted container (`shell` or `code_interpreter` using an existing container or allowlist network policy, or observed container tool activity) commits the attempt. Receiving HTTP headers or SSE `: keep-alive` comments does not cross the barrier, so pre-commit transient failures can still retry; once committed, any subsequent failure propagates immediately without duplicating partial output or container side effects.
- **Server retry directives**: Backoff respects `Retry-After` (delta seconds or HTTP-date), `retry-after-ms`, and Google RPC `google.rpc.RetryInfo` (`retryDelay`). If the requested wait exceeds ``RetryPolicy/longestServerWait``, the adapter fails fast even if the error body is interrupted or the server asks for a retry. An explicit `x-should-retry: false` header disables retries; `x-should-retry: true` allows retrying an HTTP status error before commit (except `CancellationError` and `quotaExceeded`).
- **Strict cancellation**: `CancellationError` (and cancelled `URLError`s when `Task.isCancelled` is true) is never retried and always propagates promptly.

Set `$0.execution.retryPolicy = .disabled` in the model factory's `configure` closure (which forwards ``RemoteModelConfiguration/options`` properties via `@dynamicMemberLookup`), or pass `retryPolicy: .disabled` to `listModels`, to turn off automatic retries. ``ExecutionPolicy/requestTimeout`` defaults to 120 seconds per inference request, not a deadline across retries or continuations. Discovery defaults to 30 seconds per request.

### Frame-Level SSE Idle Watchdog and Continuation Hops

- **SSE idle watchdog**: Across all three adapters and any ``HTTPTransport``, ``ExecutionPolicy/sseIdleTimeout`` defaults to 60 seconds. Set it to `nil` or a nonpositive duration to disable it. The timer resets only on a complete SSE event, not `: keep-alive` comments. Watchdog expiry raises `LanguageModelError.timeout`, while premature stream EOF, aborted or resource-limited responses, length truncation without emitted text or with pending tool calls or unfinished media, unfinished media generation, and statusless mid-stream errors raise ``RemoteModelError/responseInterrupted(providerCode:message:)`` (truncated structured outputs throw `GeneratedContent.ParsingError`, whereas length-limited free-text responses with emitted content return their accumulated text).
- **Bounded error reads**: The client reads at most 64 KiB of a non-2xx response from any transport, then cancels the transfer. Built-in transports enforce this limit even when used directly.
- **Gemini continuation hops**: `interaction.completed` ends a hop without waiting for the connection to close. When ``GeminiInteractionsModel`` receives `requires_continuation` with a continuation token, ``GeminiInteractionsModel/Executor`` automatically issues follow-up stateless hops up to ``GeminiInteractionsModel/Options/maxContinuations`` (default `4`). The adapter accumulates partial JSON across hops. If continuation is still required after exhausting `maxContinuations`, structured-output requests notify ``TokenUsageObserver`` and throw `GeneratedContent.ParsingError`, while free-text turns keep any accumulated prose and usage without executing pending tools.
