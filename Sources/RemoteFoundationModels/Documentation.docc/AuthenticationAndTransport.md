# Authentication, Privacy, and Custom Transport

Configure lazy credential providers, protect secrets across mobile proxies and request observers, customize `URLSessionHTTPTransport`, or plug in your own `HTTPTransport`.

## Overview

`RemoteFoundationModels` separates keyless executor identity from credentials, networking, and observability so `FoundationModels` executor caching remains safe and deterministic while privacy protections stay active by default.

### Keyless Executor Configurations and `RemoteAuthentication`

Every protocol's `Executor.Configuration` (``OpenAIResponsesModel/Executor/Configuration``, ``OpenAIChatCompletionsModel/Executor/Configuration``, and ``GeminiInteractionsModel/Executor/Configuration``) is an opaque `Hashable & Sendable` handle containing **zero secrets and zero closures** (mirroring Apple's `SystemLanguageModel.Executor.Configuration`). Configure endpoint URLs, model IDs, and `Codable` protocol options directly on each model instance, and attach credentials via ``RemoteAuthentication``:

```swift
// Static API key (mapped to `Authorization: Bearer` or `x-goog-api-key`)
RemoteAuthentication.apiKey("...")

// Per-request async Keychain or secret-store lookup
RemoteAuthentication.apiKey {
  try await secretStore.loadAPIKey()
}

// Custom single header (static or async, such as Azure OpenAI `api-key`)
RemoteAuthentication.header(name: "api-key", value: "...")
RemoteAuthentication.header(name: "api-key") {
  try await secretStore.loadAzureKey()
}

// Multi-header backend proxy authentication (static or async)
RemoteAuthentication.headers(["X-Gateway-Token": token, "X-Tenant-ID": tenant])
RemoteAuthentication.headers {
  ["X-Gateway-Token": try await secretStore.loadToken(), "X-Tenant-ID": tenant]
}

// Unauthenticated local servers (Ollama, vLLM, LM Studio)
RemoteAuthentication.none
```

Empty or whitespace-only API keys (``RemoteAuthentication/apiKey(_:)``, ``RemoteAuthentication/apiKey(provider:)``), empty or whitespace-only names or values in ``RemoteAuthentication/header(name:value:)`` / ``RemoteAuthentication/header(name:valueProvider:)``, and conflicting values for case-insensitively colliding header names supplied to ``RemoteAuthentication/headers(_:)`` or ``RemoteAuthentication/headers(provider:)`` fail fast with ``RemoteModelError/missingCredentials(message:)``.

### Short-Lived Backend Proxy Tokens for Distributed Apps

For shipped iOS, macOS, visionOS, and watchOS apps, keep long-lived upstream provider API keys strictly on your backend rather than embedding them in client binaries. Point `baseURL` at your backend proxy and mint short-lived per-user tokens dynamically:

- Use ``RemoteAuthentication/apiKey(provider:)`` when your proxy accepts the protocol's standard header (`Authorization: Bearer` for OpenAI endpoints, `x-goog-api-key` for Gemini).
- Use ``RemoteAuthentication/headers(provider:)`` when your proxy requires custom headers (such as `X-Gateway-Token` and `X-Tenant-ID`).

### Request Observation, Sanitization, and Token Usage

Attach ``OutboundRequestObserver`` and ``TokenUsageObserver`` to any model (and ``OutboundRequestObserver`` to ``ModelDiscoveryClient``):

```swift
let model = OpenAIResponsesModel(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey),
  outboundRequestObserver: { snapshot in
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

> Important: ``OutboundRequestObserver`` strips standard sensitive headers (`Authorization`, `Proxy-Authorization`, `x-goog-api-key`, `x-api-key`, `api-key`, `x-auth-token`, `Cookie`) and any headers supplied through ``RemoteAuthentication`` from ``OutboundRequestSnapshot/headers``. Non-standard headers in `extraHeaders`, along with ``OutboundRequestSnapshot/url`` and ``OutboundRequestSnapshot/bodyData``, remain intact for request inspection. Always supply custom credentials via ``RemoteAuthentication`` rather than `extraHeaders`, and avoid placing secrets in query strings or request bodies if your observer logs them.

``TokenUsageObserver`` receives ``RemoteTokenUsage`` after each completed inference attempt—including attempts whose output later fails client-side `@Guide` validation—while excluding failed or cancelled attempts. Output counts follow Apple's inclusive convention (``RemoteTokenUsage/outputTokens`` includes ``RemoteTokenUsage/reasoningTokens``).

### Privacy-First Storage and Transport Defaults

- **Stateless server defaults**: ``OpenAIResponsesModel`` and ``GeminiInteractionsModel`` default to ``ServerStoragePolicy/notStored`` (`"store": false`). Gemini also exposes ``GeminiInteractionsOptions/cacheControl`` (``ImplicitCacheControl``) to explicitly disable server-side implicit prefix caching via `.off`.
- **Ephemeral `URLSession` pools**: ``URLSessionHTTPTransport/shared`` pools `URLSession` instances by timeout bucket using `URLSessionConfiguration.ephemeral`, `urlCache = nil`, disabled cookie/credential storage, and `waitsForConnectivity = false`.
- **Same-origin redirect protection**: By default (``URLSessionHTTPTransport/RedirectPolicy/sameOrigin``), credentials are restored across same-origin 30x redirects and any cross-origin redirect fails with ``RemoteModelError/redirectRefused(originalURL:redirectedURL:statusCode:)``.

### Customizing `URLSessionHTTPTransport`

Configure proxies, connectivity waiting, TLS certificate pinning / mTLS, redirect handling, and error-body limits via ``URLSessionHTTPTransport/Configuration`` without re-implementing ``HTTPTransport``:

```swift
let transport = URLSessionHTTPTransport(
  configuration: .init(
    maxErrorBodyBytes: 32_768,
    redirectPolicy: .followCrossOriginStrippingCredentials,
    maxRedirects: 5,
    configureSession: { sessionConfig in
      sessionConfig.waitsForConnectivity = true
    },
    authenticationChallengeHandler: { challenge in
      // Handle TLS pinning, mTLS client certificates, or proxy auth
      (.performDefaultHandling, nil)
    }
  )
)
```

When using ``URLSessionHTTPTransport/RedirectPolicy/followCrossOriginStrippingCredentials`` or ``URLSessionHTTPTransport/RedirectPolicy/custom(_:)``, ``URLSessionHTTPTransport`` enforces a one-way credential-stripping latch: once credentials are stripped on an earlier redirect hop, subsequent hops (even back to the original origin) never re-attach them. Cancelled authentication challenges surface as ``RemoteModelError/authenticationChallengeCancelled(authenticationMethod:host:)``.

Call ``URLSessionHTTPTransport/invalidateAndCancel()`` when tearing down a dedicated transport instance early.

### Implementing a Custom `HTTPTransport`

To integrate a custom networking layer or inject deterministic offline stubs in tests, conform to ``HTTPTransport`` (implementing ``HTTPTransport/data(for:)`` and ``HTTPTransport/stream(for:)``, plus optionally overriding ``HTTPTransport/maxErrorBodyBytes``) and pass it to any model or ``ModelDiscoveryClient``. Shared protections—including sanitized request observation, pre-commit ``RetryPolicy`` arbitration, WHATWG SSE framing, and the frame-level `sseIdleTimeout` watchdog—continue to run automatically on top of any ``HTTPTransport``.
