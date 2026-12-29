# Authentication, Privacy, and Custom Transport

Reuse an endpoint for discovery and inference, observe token usage, and choose who owns the network connection pool.

## Overview

``RemoteEndpoint`` holds the base URL, credentials, additional headers, and transport for one protocol family. Share an ``OpenAIEndpoint`` across Responses and Chat Completions, or a ``GeminiEndpoint`` across native Interactions models. Each model retains independent inference policies.

```swift
let endpoint = try RemoteEndpoint.openAI(
  baseURL: proxyURL,
  authentication: .apiKey { try await tokenStore.currentToken() },
  extraHeaders: ["X-Tenant-ID": tenant]
)
let available = try await endpoint.listModels()
let model = endpoint.responsesModel(id: "gpt-6.2-sol")
```

Executor configurations are opaque `Hashable & Sendable` values. The operation address (including the native Gemini version), model ID, ``ModelSupport``, and model options determine executor identity. Credentials, additional headers, transports, callbacks, and URL user information, query, and fragment do not. Routing queries such as `api-version` come from the runtime endpoint only when the operation paths match. A direct executor call rejects a model with a different scheme, host, or effective port with ``RemoteModelError/invalidConfiguration(message:)`` before looking up credentials. Store application preferences separately from model options.

### Authentication

Use ``RemoteAuthentication/apiKey(_:)`` for the protocol's standard header: `Authorization: Bearer` for OpenAI or `x-goog-api-key` for Gemini.

When distributing an app, keep long-lived provider keys on your backend. Point `baseURL` at your proxy and have it issue short-lived tokens for each user. Use `.apiKey { ... }` if the proxy accepts the standard header, or `.headers { ... }` for custom headers.

``RemoteAuthentication/apiKey(provider:)`` and ``RemoteAuthentication/headers(provider:)`` call the provider once when preparing a catalog lookup or inference turn. All pages, retries, and Gemini continuation hops in that operation reuse the same credentials. The next lookup or turn calls the provider again.

If the provider throws, no request is sent. Model discovery propagates the original error. Inference reports ``RemoteModelError/missingCredentials(message:)`` without including the provider's description, or `CancellationError` for cancellation.

```swift
let standard = RemoteAuthentication.apiKey(key)
let customHeader = RemoteAuthentication.headers(["x-api-key": key])
let proxy = RemoteAuthentication.headers {
  ["X-Proxy-Token": try await tokenStore.currentToken(), "X-Account": account]
}
let none = RemoteAuthentication.none
```

The endpoint marks authentication headers as sensitive. Use `extraHeaders` only for nonsecret metadata. Header names are case-insensitive: authentication takes precedence over required protocol headers, then extra headers, then defaults. Blank credentials and conflicting authentication header values fail before dispatch with ``RemoteModelError/missingCredentials(message:)``, while conflicting `extraHeaders` values fail with ``RemoteModelError/invalidConfiguration(message:)``.

### Usage and privacy

Your app chooses the endpoint, obtains consent, and decides what to send, save, export, or log. Requests can include earlier conversation turns, tool results, and attachments. Retries and continuation hops can send the same content again.

Keep transcripts separate by account and tenant. Their [replay metadata](doc:StructuredOutputAndTools#Reasoning-Continuity-Pruning-and-Origin-Isolation) can contain complete URLs with temporary credentials. Treat [structured error details](doc:ErrorHandlingAndRetries) as sensitive too. The library doesn't save transcripts to disk or send usage reports to an analytics service.

Set ``RemoteModelConfiguration/tokenUsageObserver`` inside the model factory's `configure` closure (alongside any protocol options forwarded via `@dynamicMemberLookup`) to receive ``RemoteTokenUsage`` for completed attempts, including output that subsequently fails client-side validation. Failed or cancelled attempts do not contribute usage. If a Gemini continuation fails, the observer still receives the total from previously completed hops once.

```swift
let model = endpoint.responsesModel(id: "gpt-6.2-sol") {
  $0.tokenUsageObserver = { usage in
    print("Input: \(usage.inputTokens), cached: \(usage.cachedInputTokens)")
    print("Output: \(usage.outputTokens), reasoning: \(usage.reasoningTokens)")
  }
}
```

Output tokens already include reasoning tokens. Gemini reports them separately, so the adapter sets `output.totalTokenCount` to `total_output_tokens + total_thought_tokens` and `output.reasoningTokenCount` to `total_thought_tokens`. For `requires_action` or a tool-only turn, it attaches usage to `.toolCalls`, falling back to `.reasoning` if there is no tool-call entry.

Responses and Gemini Interactions send `"store": false`. Gemini's implicit prefix cache is separate: set ``GeminiInteractionsModel/Options/cacheWrites`` to `.off` to request no new writes. This doesn't prevent reads of cached prefixes or guarantee zero retention.

### Borrow or own a transport

Endpoints borrow ``HTTPTransports/shared`` by default. Both built-in choices use ephemeral sessions without a URL cache, cookies, or shared credential storage. They restore credentials on same-origin redirects and refuse cross-origin redirects.

To isolate an account, keep the closure returned by ``HTTPTransports/makeDedicated()`` with the account owner, and pass only the transport to its endpoints:

```swift
let dedicated = HTTPTransports.makeDedicated()
let endpoint = try RemoteEndpoint.openAI(
  baseURL: proxyURL,
  authentication: .apiKey(token),
  transport: dedicated.transport
)
// At sign-out, after using the endpoint:
dedicated.close()
```

Closing is permanent and idempotent. It cancels pending requests and open response streams. The next read throws `CancellationError` even when the stream has queued bytes or events. Closing from a usage callback also prevents delivery of tool calls that have not yet been emitted. Further sends fail without retrying. Other transports remain usable.

### Custom transport

Implement ``HTTPTransport/send(_:)`` to integrate a networking stack or wrap a built-in transport:

```swift
import Foundation
import RemoteFoundationModels

struct TracingTransport: HTTPTransport {
  let base: any HTTPTransport

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    var traced = request
    traced.headers["X-Request-ID"] = UUID().uuidString
    return try await base.send(traced)
  }
}
```

The transport receives **unredacted** credentials and content. Do not log headers, URLs, prompts, or attachments without appropriate redaction. A replacement network stack is responsible for redirect safety, credential protection, and propagating cancellation to the underlying transfer.

Return ``HTTPResponse`` with headers and a single stream of byte chunks, including for non-2xx statuses. The library collects catalog pages, handles SSE and JSON responses, and reads at most 64 KiB of error content. ``HTTPResponse/cancel()`` must stop the producer and unblock pending reads. The library still enforces frame-level idle timeouts and the committed output barrier with any transport.
